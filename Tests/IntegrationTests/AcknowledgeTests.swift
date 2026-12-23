import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// The rows of `sb ls --json`.
  func lsRows() throws -> [JSON] {
    try #require(JSON.parse(try sb("ls", "--json"))?.array)
  }

  /// The session's row in `sb ls --json`.
  func listed(_ id: String) throws -> JSON {
    try #require(try lsRows().first { $0["id"]?.string == id })
  }

  /// The number of the session's events of the kind after the event `mark`.
  func count(_ kind: String, of id: String, after mark: Int64 = 0) throws -> Int {
    try events(id, after: mark).filter { $0.kind == kind }.count
  }
}

/// `sb ack` takes a session out of the Inbox until its reason changes or a new turn starts.
@Suite(.blocking(timeLimit: .seconds(120))) struct AcknowledgeTests {
  static let readTheReply = "read its last reply and decide what's next"

  // Acknowledging

  @Test func acknowledgedSessionIsWaitingWithTheSameReason() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)

    try sbd.sb("ack", s.id)

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "waiting")
    #expect(row["reason"]?.string == AcknowledgeTests.readTheReply)
    #expect(row["acknowledged"]?.bool == true)
    #expect(row["board"]?["holder"]?.string == "you")
  }

  @Test func acknowledgedSessionLeavesTheInbox() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)

    try sbd.sb("ack", s.id)

    #expect(try sbd.listed(s.id)["triage"] == nil)
    #expect(try !sbd.triage().map(\.id).contains(s.id))
  }

  @Test func acknowledgingLeavesTheSessionsWaitsNotesAndDoneFlag() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("note", s.id, "check the logs")
    let before = try sbd.get(s.id)

    try sbd.sb("ack", s.id)

    let after = try sbd.get(s.id)
    #expect(after.waits == before.waits)
    #expect(after.notes == before.notes)
    #expect(after.markedDone == before.markedDone)
  }

  @Test func acknowledgingSendsNothingToTheSession() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    let sent = try sbd.count("sent", of: s.id)
    let runs = sbd.stubArgs().count

    try sbd.sb("ack", s.id)

    #expect(try sbd.count("sent", of: s.id) == sent)
    #expect(try sbd.count("ack", of: s.id) == 1)
    #expect(sbd.stubArgs().count == runs)
  }

  @Test func ackRequestReturnsTheAcknowledgedSummary() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)

    let got = try sbd.client.call("ack", ["session": .string(s.id)], as: SessionSummary.self)

    #expect(got.id == s.id)
    #expect(got.state == .waiting)
    #expect(got.acknowledged == true)
  }

  @Test func acknowledgingAnAcknowledgedSessionRecordsNoSecondEvent() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)

    let again = try JSONCoding.decode(SessionSummary.self, from: try sbd.sb("ack", "--json", s.id))

    #expect(again.acknowledged == true)
    #expect(try sbd.count("ack", of: s.id) == 1)
  }

  @Test func lsAndGetMarkTheReasonAcknowledged() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)

    try sbd.sb("ack", s.id)

    #expect(try sbd.sb("ls").contains("\(AcknowledgeTests.readTheReply) (acknowledged)"))
    #expect(try sbd.sb("get", s.id).contains("\(AcknowledgeTests.readTheReply) (acknowledged)"))
  }

  @Test func lsDoesNotMarkAnUnacknowledgedReason() throws {
    let sbd = try Instance()
    _ = try needsYouSession(sbd)

    #expect(try !sbd.sb("ls").contains("(acknowledged)"))
  }

  @Test func acknowledgmentSurvivesAnSbdRestart() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)

    sbd.stopSbd()
    try sbd.startSbd()

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "waiting")
    #expect(row["acknowledged"]?.bool == true)
  }

  // Coming back

  @Test func newTurnThatStopsAgainBringsTheSessionBack() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)

    try sbd.sb("send", s.id, "again")

    try sbd.waitFor(s.id, "the second reply") { $0.lastReply == "Done: again" && $0.state == .needsYou }
    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "needs_you")
    #expect(row["acknowledged"] == nil)
  }

  @Test func undoRestoresTheSessionToNeedsYou() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)

    try sbd.sb("ack", "--undo", s.id)

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "needs_you")
    #expect(row["reason"]?.string == AcknowledgeTests.readTheReply)
    #expect(row["acknowledged"] == nil)
    #expect(try sbd.count("unack", of: s.id) == 1)
  }

  @Test func undoOfAnUnacknowledgedSessionIsRefused() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)

    let r = try sbd.run(["ack", "--undo", s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("isn't acknowledged"))
    #expect(try sbd.count("unack", of: s.id) == 0)
  }

  /// The PR's head moves, so the acknowledged Ready to merge item comes back.
  @Test func pushBringsAnAcknowledgedReadyToMergeSessionBack() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try MergeTests().readySession(sbd)
    try sbd.sb("ack", s.id)
    #expect(try sbd.listed(s.id)["acknowledged"]?.bool == true)

    github.change(MergeTests.number) { $0["headRefOid"] = "pushed" }
    try sbd.poll(all: true)

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "ready_to_merge")
    #expect(row["acknowledged"] == nil)
  }

  @Test func conflictBringsAnAcknowledgedReadyToMergeSessionBackAsNeedsYou() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withMergeStub(github)
    let s = try MergeTests().readySession(sbd)
    try sbd.sb("ack", s.id)

    github.change(MergeTests.number) { $0["mergeable"] = "CONFLICTING" }
    try sbd.poll(all: true)

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "needs_you")
    #expect(row["reason"]?.string == "merge main in; #18303 conflicts with main")
    #expect(row["acknowledged"] == nil)
  }

  /// The conflict's item leads the decision that the model's summary found, so each takes its own ack.
  @Test func acknowledgingARuleLeavesTheDecisionBehindItInTheInbox() throws {
    let github = try FakeGitHub()
    github.change(MergeTests.number) { $0["mergeable"] = "CONFLICTING" }
    let sbd = try Instance.withMergeStub(github)
    let labels = ["Keep the disk cache", "Keep the memory cache"]
    let answer: JSON = [
      "title": "Pick a cache", "kind": "decision", "summary": "Both caches pass the tests.",
      "options": .array(labels.map { ["label": .string($0), "message": .string("\($0).")] }),
    ]
    try answer.text.write(toFile: "\(sbd.home.path)/summary-answer.json", atomically: true, encoding: .utf8)
    let s = try MergeTests().readySession(sbd)
    try sbd.waitForTriageEvent(s.id)
    try #require(try sbd.get(s.id).triage?.source == .rule)

    try sbd.sb("ack", s.id)

    let decision = try sbd.listed(s.id)
    #expect(decision["state"]?.string == "needs_you")
    #expect(decision["acknowledged"] == nil)
    #expect(decision["triage"]?["title"]?.string == "Pick a cache")
    #expect(decision["triage"]?["options"]?.array?.prefix(2).compactMap { $0["label"]?.string } == labels)
    #expect(try sbd.triage().map(\.id).contains(s.id))

    try sbd.sb("ack", "--undo", s.id)

    #expect(try sbd.get(s.id).triage?.source == .rule)

    try sbd.sb("ack", s.id)
    try sbd.sb("ack", s.id)

    let waiting = try sbd.listed(s.id)
    #expect(waiting["state"]?.string == "waiting")
    #expect(waiting["acknowledged"]?.bool == true)
    #expect(try !sbd.triage().map(\.id).contains(s.id))
    #expect(try sbd.count("ack", of: s.id) == 3)

    try sbd.sb("ack", "--undo", s.id)

    let back = try sbd.listed(s.id)
    #expect(back["state"]?.string == "needs_you")
    #expect(back["acknowledged"] == nil)
    #expect(try sbd.triage().map(\.id).contains(s.id))
  }

  /// The question goes to the decisions that show in place of the acknowledged conflict, and the clarifying turn
  /// leaves them in the Inbox.
  @Test func askingAboutADecisionBehindAnAcknowledgedRuleKeepsTheDecisions() throws {
    let github = try FakeGitHub()
    github.change(MergeTests.number) { $0["mergeable"] = "CONFLICTING" }
    let sbd = try Instance.withMergeStub(github)
    let decisions: [JSON] = ["Which cache?", "How large?"].enumerated().map { i, question in
      [
        "number": .number(Double(i + 1)), "header": .string("Choice \(i + 1)"), "question": .string(question),
        "options": [["label": "A"], ["label": "B"]],
      ]
    }
    let answer: JSON = [
      "title": "Pick a cache", "kind": "decision", "summary": "Both caches pass the tests.", "options": [],
      "decisions": .array(decisions),
    ]
    try answer.text.write(toFile: "\(sbd.home.path)/summary-answer.json", atomically: true, encoding: .utf8)
    let s = try MergeTests().readySession(sbd)
    try sbd.waitForTriageEvent(s.id)
    try #require(try sbd.get(s.id).triage?.source == .rule)
    try sbd.sb("ack", s.id)

    try sbd.sb("decide", s.id, "--ask", "1", "why not both?", "--timeout", "20")

    let after = try sbd.listed(s.id)
    #expect(after["state"]?.string == "needs_you")
    #expect(after["triage"]?["title"]?.string == "Pick a cache")
    #expect(after["triage"]?["decisions"]?.array?.count == 2)
  }

  // Refusals

  /// The caller and the target can each name the session by its id, its
  /// name, or a prefix of its id.
  @Test(arguments: [("id", "id"), ("name", "id"), ("prefix", "id"), ("id", "name"), ("id", "prefix")])
  func sessionCantAcknowledgeItself(_ target: String, _ caller: String) throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd, name: "worker")
    func ref(_ form: String) -> String {
      switch form {
      case "name": s.name
      case "prefix": String(s.id.prefix(s.id.count - 1))
      default: s.id
      }
    }

    let r = try sbd.run(["ack", ref(target)], env: ["CLAUDECODE": "1", "SB_SESSION_ID": ref(caller)])

    #expect(r.status != 0)
    #expect(r.stderr.contains("can't acknowledge itself"))
    #expect(try sbd.get(s.id).state == .needsYou)
    #expect(try sbd.count("ack", of: s.id) == 0)
  }

  @Test func ackRequestWithTheTargetAsCallerIsRefused() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)

    #expect(throws: APIError.self) {
      try sbd.client.call("ack", ["session": .string(s.id), "caller": .string(s.id)])
    }
    #expect(try sbd.get(s.id).state == .needsYou)
  }

  @Test func undoByTheSessionItselfIsRefused() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)

    let r = try sbd.run(["ack", "--undo", s.id], env: ["CLAUDECODE": "1", "SB_SESSION_ID": s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("can't acknowledge itself"))
    #expect(try sbd.get(s.id).acknowledged == true)
  }

  /// The Manager runs inside Claude Code with its own SB_SESSION_ID.
  @Test func anotherSessionCanAcknowledgeTheSession() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd, name: "worker")
    let manager = try sbd.new(name: "manager")

    try sbd.sb(["ack", s.id], env: ["CLAUDECODE": "1", "SB_SESSION_ID": manager.id])

    let after = try sbd.get(s.id)
    #expect(after.state == .waiting)
    #expect(after.acknowledged == true)
  }

  @Test func ackWithoutASessionIsRefused() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)

    let r = try sbd.run(["ack"], env: ["CLAUDECODE": "1", "SB_SESSION_ID": s.id])

    #expect(r.status != 0)
    #expect(try sbd.count("ack", of: s.id) == 0)
  }

  @Test func ackOfAWorkingSessionIsRefused() throws {
    let sbd = try Instance()
    let s = try sbd.new(prompt: "slow 60", name: "busy")
    let working = try sbd.waitFor(s.id, "the slow tool call") { $0.state == .working }

    let r = try sbd.run(["ack", s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("busy isn't in the Inbox"))
    #expect(try sbd.count("ack", of: working.id) == 0)
  }

  @Test func ackOfAWaitingSessionIsRefusedWithItsReason() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd, name: "blocked")
    try sbd.sb("wait", s.id, "CI", "on", "#12")

    let r = try sbd.run(["ack", s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("blocked isn't in the Inbox: CI on #12"))
    #expect(try sbd.count("ack", of: s.id) == 0)
  }

  @Test func ackOfADoneSessionIsRefused() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd, name: "finished")
    try sbd.sb("done", s.id)

    let r = try sbd.run(["ack", s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("finished isn't in the Inbox: marked done"))
  }
}

/// An acknowledgment holds the session in Waiting only until its recheck time.
extension AcknowledgeTests {
  static let minuteMs: Int64 = 60_000

  /// manager-redesign (sni5dx): an acknowledged session that stopped and was
  /// opened again without a prompt, so no new turn cleared the acknowledgment.
  func acknowledgedAndReopened(_ sbd: Instance) throws -> SessionSummary {
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)
    try sbd.sb("stop", s.id)
    // `open` launches claude only once the stopped one has exited.
    try sbd.waitFor(s.id, "the exit") { !$0.live && $0.claudePid == nil }
    try sbd.sb("open", s.id)
    return try sbd.waitFor(s.id, "the reopened claude") { $0.live }
  }

  @Test func reopeningWithoutAPromptKeepsTheAcknowledgment() throws {
    let sbd = try Instance()
    let s = try acknowledgedAndReopened(sbd)

    #expect(try sbd.count("UserPromptSubmit", of: s.id) == 1)
    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "waiting")
    #expect(row["acknowledged"]?.bool == true)
  }

  @Test func acknowledgmentHoldsForFiftyNineMinutes() throws {
    let sbd = try Instance()
    let s = try acknowledgedAndReopened(sbd)

    try sbd.advanceClock(59 * AcknowledgeTests.minuteMs)

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "waiting")
    #expect(row["acknowledged"]?.bool == true)
  }

  @Test func acknowledgmentWithoutANewPromptExpiresAfterAnHour() throws {
    let sbd = try Instance()
    let s = try acknowledgedAndReopened(sbd)

    try sbd.advanceClock(61 * AcknowledgeTests.minuteMs)

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "needs_you")
    #expect(row["reason"]?.string?.contains("acknowledged") == true)
    #expect(row["acknowledged"] == nil)
  }

  @Test func expiredReasonSaysWhenTheSessionWasAcknowledged() throws {
    let sbd = try Instance()
    let s = try acknowledgedAndReopened(sbd)

    try sbd.advanceClock(61 * AcknowledgeTests.minuteMs)

    let reason = try #require(try sbd.listed(s.id)["reason"]?.string)
    #expect(reason.hasPrefix("\(AcknowledgeTests.readTheReply) (acknowledged "), Comment(rawValue: reason))
    #expect(reason.hasSuffix(", time to recheck)"), Comment(rawValue: reason))
  }

  @Test func expiredAcknowledgmentReturnsTheSessionToTheInbox() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)

    try sbd.advanceClock(61 * AcknowledgeTests.minuteMs)

    #expect(try sbd.triage().map(\.id).contains(s.id))
  }

  @Test func lsDropsTheAcknowledgedMarkAfterTheRecheck() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)

    try sbd.advanceClock(61 * AcknowledgeTests.minuteMs)

    #expect(try !sbd.sb("ls").contains("(acknowledged)"))
    #expect(try sbd.get(s.id).acknowledged != true)
  }

  @Test func acknowledgingAgainAfterTheRecheckMovesTheSessionBackToWaiting() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)
    try sbd.advanceClock(61 * AcknowledgeTests.minuteMs)
    #expect(try sbd.listed(s.id)["state"]?.string == "needs_you")

    try sbd.sb("ack", s.id)

    let row = try sbd.listed(s.id)
    #expect(row["state"]?.string == "waiting")
    #expect(row["reason"]?.string == AcknowledgeTests.readTheReply)
    #expect(row["acknowledged"]?.bool == true)
    #expect(try sbd.count("ack", of: s.id) == 2)
  }

  @Test func undoOfAnExpiredAcknowledgmentIsRefused() throws {
    let sbd = try Instance()
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)
    try sbd.advanceClock(61 * AcknowledgeTests.minuteMs)

    let r = try sbd.run(["ack", "--undo", s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("isn't acknowledged"))
    #expect(try sbd.count("unack", of: s.id) == 0)
  }

  @Test func recheckSecondsInTheConfigSetTheAcknowledgmentsRecheck() throws {
    let sbd = try Instance(config: ["recheckSeconds": ["acknowledged": 120]])
    let s = try needsYouSession(sbd)
    try sbd.sb("ack", s.id)
    try sbd.advanceClock(60_000)
    #expect(try sbd.listed(s.id)["state"]?.string == "waiting")

    try sbd.advanceClock(61_000)

    #expect(try sbd.listed(s.id)["state"]?.string == "needs_you")
  }
}
