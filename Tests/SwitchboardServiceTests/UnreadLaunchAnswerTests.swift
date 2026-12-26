import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A choice on a card whose first answer launched claude on a host, and the host has not yet shown why that claude
/// exited (#1149).
@Suite struct UnreadLaunchAnswerTests {
  /// A session on the host whose card's option launched claude with "ship it", as `deliver` and `startClaude` record
  /// it. Its Claude pane is dead. The live cap of 0 queues each start. sbd uses a host's read only after a reconcile
  /// finished on its connection, so the session reads `.unknown` without `reconciled`.
  static func answerWithALaunch(
    _ service: Service, cwd: String = "/srv/repo", prompt: String = "ship it", answers: Bool = true,
    reconciled: Bool = true
  ) throws -> TriageItem {
    var session = Session(id: "s1", name: "s1", cwd: cwd, claudeSessionId: "u-s1", created: 5)
    session.host = "mini"
    session.started = true
    try service.store.save(session)
    try service.queue.sync {
      service.entries["s1"] = Service.Entry(session: session)
      service.liveCap = 0
      var read = Service.Snapshot()
      read.taken = nowMs()
      read.connection = try #require(service.sites.site(.host("mini"))).prepare().epoch
      service.install(read, onSite: .host("mini"))
      if reconciled { service.siteStates[.host("mini")]?.reconciledOn = read.connection }
      service.entries["s1"]?.facts.apply(event("UserPromptSubmit", 1, ["prompt": "go"]))
      service.entries["s1"]?.facts.apply(stop(2, 2, "Pushed."))
    }
    let card: JSON = [
      "summary": "It asks which way to go.", "options": [["label": "Ship it", "action": "send", "message": "ship it"]],
    ]
    let set = service.handleOnLargeStack(Request(op: "summary-set", args: ["session": "s1", "card": card]))
    try #require(set.ok, "\(set.error ?? "")")
    let item = try service.shownItem("s1")
    try service.queue.sync {
      _ = try recordResume(
        service, with: prompt, extra: answers ? [Triage.answersKey: .string(item.ref)] : [:])
    }
    return item
  }

  static func pending(_ service: Service) -> [String]? {
    service.queue.sync { service.entries["s1"]?.pending.map(\.text) }
  }

  static func expectRefusedAsUnread(_ service: Service, _ item: TriageItem) throws {
    let response = try AnsweredSummaryCardServiceTests.choose(service, item)

    #expect(response.error?.contains("can't tell yet") == true, "\(response.error ?? "sent")")
    #expect(try AnsweredSummaryCardServiceTests.sent(service).count == 1)
    #expect(pending(service) == [])
  }

  static func claudeState(_ service: Service) -> Service.ClaudeState {
    service.queue.sync { service.claudeState("s1") }
  }

  /// Makes each capture of the dead pane run until its timeout, while the host still answers the reads of its panes.
  /// The timeouts keep their real length, because a short one can end those reads too.
  static func hangCaptures(_ folder: String) throws {
    try Data().write(to: URL(fileURLWithPath: "\(folder)/hang"))
  }

  @Test(.timeLimit(.minutes(1)))
  func aChoiceIsRefusedUntilTheHostShowsTheDeadPane() throws {
    try withDeadPaneTmux(AnsweredSummaryCardServiceTests.refusedScreen) { _, service, folder in
      let item = try Self.answerWithALaunch(service)
      try Self.hangCaptures(folder)
      try #require(Self.claudeState(service) == .stopped)

      try Self.expectRefusedAsUnread(service, item)

      #expect(Self.claudeState(service) == .stopped)
      #expect(try String(contentsOfFile: "\(folder)/args", encoding: .utf8).contains("capture-pane"))
      try FileManager.default.removeItem(atPath: "\(folder)/hang")

      let read = try AnsweredSummaryCardServiceTests.choose(service, item)

      #expect(read.error?.contains("already holds your answer") == true, "\(read.error ?? "sent")")
      #expect(try AnsweredSummaryCardServiceTests.sent(service).count == 1)
      #expect(Self.pending(service) == ["ship it"])
    }
  }

  /// The host's list of panes got no answer, so sbd can't tell whether claude stopped.
  @Test(.timeLimit(.minutes(1)))
  func aChoiceIsRefusedWhileTheHostsPanesAreUnread() throws {
    try withDeadPaneTmux(AnsweredSummaryCardServiceTests.refusedScreen) { b, service, folder in
      let item = try Self.answerWithALaunch(service, reconciled: false)
      try makeUnanswered("a read that its timeout ends", b, service, folder: folder)
      service.queue.sync { service.install(nil, onSite: .host("mini")) }

      try Self.expectRefusedAsUnread(service, item)
    }
  }

  /// The launch's prompt answers no card, so the choice is the card's first answer. sbd refuses to start claude in a
  /// folder that doesn't exist, so the session's folder is a real one.
  @Test(.timeLimit(.minutes(1)))
  func aChoiceGoesWhenTheUnreadLaunchAnsweredNothing() throws {
    try withDeadPaneTmux(AnsweredSummaryCardServiceTests.refusedScreen) { _, service, folder in
      let item = try Self.answerWithALaunch(service, cwd: folder, prompt: "Report from s2.", answers: false)
      try Self.hangCaptures(folder)

      let response = try AnsweredSummaryCardServiceTests.choose(service, item)

      #expect(response.ok, "\(response.error ?? "")")
      #expect(service.queue.sync { service.entries["s1"]?.facts.codeModeRefusedLaunch } == nil)
    }
  }

  /// A claude that is still starting can read the first answer, so sbd doesn't refuse the choice for an unread host.
  @Test(.timeLimit(.minutes(1)))
  func aStartingClaudeDoesNotCountAsUnread() throws {
    try withDeadPaneTmux(AnsweredSummaryCardServiceTests.refusedScreen) { _, service, _ in
      let item = try Self.answerWithALaunch(service)

      service.queue.sync {
        #expect(throws: APIError.self) { try service.refuseUnreadAnswer("s1", ref: item.ref) }
        service.markStarting(service.paneName("s1", .claude))
        #expect(throws: Never.self) { try service.refuseUnreadAnswer("s1", ref: item.ref) }
      }
    }
  }

  /// The user can still add to the first answer.
  @Test(.timeLimit(.minutes(1)))
  func aTypedMessageGoesWhileTheLaunchIsUnread() throws {
    try withDeadPaneTmux(AnsweredSummaryCardServiceTests.refusedScreen) { _, service, folder in
      let item = try Self.answerWithALaunch(service, cwd: folder)
      try Self.hangCaptures(folder)

      let response = AnsweredSummaryCardServiceTests.send(
        service, "ship it tomorrow", ["ref": .string(item.ref), "via": "inbox"])

      #expect(response.ok, "\(response.error ?? "")")
      #expect(service.queue.sync { service.entries["s1"]?.facts.codeModeRefusedLaunch } == nil)
    }
  }
}
