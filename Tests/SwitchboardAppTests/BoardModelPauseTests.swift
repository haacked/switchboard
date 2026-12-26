import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The app's Pause and Resume buttons, and a due pause's Remind Me Again, Clear Reminder, and Keep Waiting. sbd
/// refuses a request that names both a session and a group, so a session button sends only `session` and a lane
/// button sends only `group`. A one-click pause sends no reason, condition, or message.
@MainActor
@Suite struct BoardModelPauseTests {
  // MARK: One session

  @Test func pauseSendsPauseForTheSession() async {
    let sent = await firstRequest { $0.pause("s1") }

    #expect(sent.op == "pause")
    #expect(sent.args["session"] == "s1")
  }

  @Test func pauseNamesNoGroup() async {
    let sent = await firstRequest { $0.pause("s1") }

    #expect(sent.args["group"] == nil)
  }

  @Test(arguments: ["reason", "until", "message"])
  func pauseSendsNoReasonConditionOrMessage(_ field: String) async {
    let sent = await firstRequest { $0.pause("s1") }

    #expect(sent.args[field] == nil)
  }

  @Test func pauseUntilSendsTheTimeAsWholeSeconds() async {
    let until = Date(timeIntervalSince1970: 1_800_000_000.7)
    let sent = await firstRequest { $0.pause("s1", until: until) }

    #expect(sent.op == "pause")
    #expect(sent.args["session"] == "s1")
    #expect(sent.args["until"] == "2027-01-15T08:00:00Z")
    #expect(sent.args["group"] == nil)
  }

  @Test func theOpenReminderPickerCountsAsASheet() {
    let model = offlineModel()
    model.pickingReminderTime = "s1"
    #expect(model.presentingSheet)
  }

  @Test func theOpenPausePickerCountsAsASheet() {
    let model = offlineModel()
    #expect(!model.presentingSheet)
    model.pickingPauseTime = "s1"
    #expect(model.presentingSheet)
  }

  @Test func theOpenPauseUntilReplySheetCountsAsASheet() {
    let model = offlineModel()
    #expect(!model.presentingSheet)
    model.openPauseUntilReply("s1")
    #expect(model.presentingSheet)
    model.pausingUntilReply = nil
    #expect(!model.presentingSheet)
  }

  @Test func theOpenNotesSheetCountsAsASheet() {
    let model = offlineModel()
    #expect(!model.presentingSheet)
    model.editingNotes = "s1"
    #expect(model.presentingSheet)
  }

  @Test func resumeStillSendsResumeForTheSession() async {
    let sent = await firstRequest { $0.resume("s1") }

    #expect(sent.op == "resume")
    #expect(sent.args["session"] == "s1")
    #expect(sent.args["group"] == nil)
  }

  /// The second one would fail with "already running" once the first one started claude.
  @Test func aSecondResumeWhileTheFirstIsInFlightSendsNoRequest() async {
    let (model, sent) = recordingModel()

    model.resume("s1")
    model.resume("s1")
    await sent.wait(for: "resume")
    await SwitchboardAppTests.pause()

    #expect(sent.ops == ["resume"])
  }

  @Test func aResumeThatLeavesASavedFileBehindSaysSoInTheBanner() async throws {
    var files = ReturnedFiles()
    files.returned = [".notes"]
    files.kept = [ReturnedFiles.Kept(path: ".env", saved: "/saved/.env", reason: "its place is taken")]
    let reply = JSON.object(["returned_files": try JSON(encoding: files)])
    let model = offlineModel()
    model.send = { op, _ in op == "resume" ? reply : .null }

    model.resume("s1")
    await settle { model.actionError != nil }

    #expect(model.actionError?.contains("/saved/.env") == true, "\(model.actionError ?? "nil")")
    #expect(model.actionError?.contains(".notes") == false)
  }

  @Test func aRefusedPauseShowsSbdsErrorInTheBanner() async {
    let model = offlineModel()
    model.send = { _, _ in throw Refusal(description: "s1 is a follow-up that hasn't started") }

    model.pause("s1")
    await settle { model.actionError != nil }

    #expect(model.actionError == "pause: s1 is a follow-up that hasn't started")
  }

  // MARK: A second click

  nonisolated static let until = Date(timeIntervalSince1970: 1_800_000_000)

  nonisolated static let secondClicks: [Named<@MainActor @Sendable (BoardModel) -> Void>] = [
    Named("pauseTwice") {
      $0.pause("s1")
      $0.pause("s1")
    },
    Named("pauseThenPauseUntil") {
      $0.pause("s1")
      $0.pause("s1", until: until)
    },
    Named("pauseUntilThenPause") {
      $0.pause("s1", until: until)
      $0.pause("s1")
    },
    Named("pauseUntilTwice") {
      $0.pause("s1", until: until)
      $0.pause("s1", until: until.addingTimeInterval(3_600))
    },
  ]

  /// The worker runs one request at a time, so an unguarded second request arrives after the first one's answer.
  @Test(arguments: secondClicks)
  func aSecondClickWhileThePauseIsInFlightSendsOneRequest(
    _ clicks: Named<@MainActor @Sendable (BoardModel) -> Void>
  ) async {
    let (model, sent) = recordingModel()

    clicks.value(model)
    await sent.wait(for: "pause")
    await SwitchboardAppTests.pause()

    #expect(sent.ops == ["pause"])
  }

  @Test func pausingOneSessionLeavesAnotherFree() async {
    let (model, sent) = recordingModel()

    model.pause("s1")
    model.pause("s2")
    await settle { sent.value.count == 2 }

    #expect(sent.value.map { $0.args["session"] } == ["s1", "s2"])
  }

  @Test(arguments: [false, true])
  func aPauseAfterTheFirstOneEndsSendsAgain(refused: Bool) async {
    let (model, sent) = recordingModel(refuse: { _, _ in refused ? "no" : nil })
    model.pause("s1")
    await sent.wait(for: "pause")
    await SwitchboardAppTests.pause()

    model.pause("s1", until: Self.until)
    await settle { sent.value.count == 2 }

    #expect(sent.ops == ["pause", "pause"])
  }

  // MARK: A due pause

  @Test func remindAgainAtATimeSendsPauseReminderForTheSession() async {
    let at = Date(timeIntervalSince1970: 1_800_000_000.7)
    let sent = await firstRequest { $0.remindAgain("s1", at: at) }

    #expect(sent.op == "pause-reminder")
    #expect(sent.args["session"] == "s1")
    #expect(sent.args["at"] == "2027-01-15T08:00:00Z")
  }

  @Test func remindAgainSendsNoClearAndNoGroup() async {
    let sent = await firstRequest { $0.remindAgain("s1", at: Date(timeIntervalSince1970: 1_800_000_000)) }

    #expect(sent.args["clear"] == nil)
    #expect(sent.args["group"] == nil)
  }

  /// sbd reads `at` with `Wait.parseTime`, which refuses fractional seconds.
  @Test func remindAgainAtADateWithFractionalSecondsSendsATimeSbdReads() async throws {
    let at = Date(timeIntervalSince1970: 1_800_000_000.25)

    let sent = await firstRequest { $0.remindAgain("s1", at: at) }

    let text = try #require(sent.args["at"]?.string)
    let parsed = try #require(Wait.parseTime(text, now: 0))
    #expect(abs(Double(parsed) / 1000 - at.timeIntervalSince1970) < 1)
  }

  /// Remind Me Again's "In <remindAfter>" item sends the interval, not a time, so sbd keeps `remindAfter` and the
  /// next reminder offers the same item again.
  @Test(arguments: [Int64(432_000_000), 129_600_000, 5_400_000, 604_800_000, 90_000])
  func remindAgainAfterAnIntervalSendsTextThatKeepsTheInterval(_ after: Int64) async throws {
    let sent = await firstRequest { $0.remindAgain("s1", after: after) }

    let text = try #require(sent.args["at"]?.string)
    let now = nowMs()
    let reminder = try Pause.parseReminder(text, flag: "--remind-again", until: nil, now: now)
    #expect(sent.op == "pause-reminder")
    #expect(reminder.after == after)
    #expect(reminder.at == now + after)
  }

  @Test func clearReminderSendsPauseReminderWithClear() async {
    let sent = await firstRequest { $0.clearReminder("s1") }

    #expect(sent.op == "pause-reminder")
    #expect(sent.args["session"] == "s1")
    #expect(sent.args["clear"] == true)
  }

  /// sbd refuses a `pause-reminder` that has both `at` and `clear`.
  @Test func clearReminderSendsNoTime() async {
    let sent = await firstRequest { $0.clearReminder("s1") }

    #expect(sent.args["at"] == nil)
    #expect(sent.args["group"] == nil)
  }

  @Test func keepWaitingSendsPauseKeepWaitingForTheSession() async {
    let sent = await firstRequest { $0.keepWaiting("s1") }

    #expect(sent.op == "pause-keep-waiting")
    #expect(sent.args["session"] == "s1")
    #expect(sent.args["group"] == nil)
  }

  @Test func aRefusedKeepWaitingShowsSbdsErrorInTheBanner() async {
    let model = offlineModel()
    model.send = { _, _ in throw Refusal(description: "s1 has no answer from Slack to keep waiting past") }

    model.keepWaiting("s1")
    await settle { model.actionError != nil }

    #expect(model.actionError == "pause-keep-waiting: s1 has no answer from Slack to keep waiting past")
  }

  @Test func aRefusedRemindAgainShowsSbdsErrorInTheBanner() async {
    let model = offlineModel()
    model.send = { _, _ in throw Refusal(description: "s1 isn't paused") }

    model.remindAgain("s1", at: Date(timeIntervalSince1970: 1_800_000_000))
    await settle { model.actionError != nil }

    #expect(model.actionError == "pause-reminder: s1 isn't paused")
  }

  // MARK: A group lane

  @Test func pauseGroupSendsPauseForTheGroup() async {
    let sent = await firstRequest { $0.pauseGroup("g1") }

    #expect(sent.op == "pause")
    #expect(sent.args["group"] == "g1")
  }

  @Test func pauseGroupNamesNoSession() async {
    let sent = await firstRequest { $0.pauseGroup("g1") }

    #expect(sent.args["session"] == nil)
  }

  @Test(arguments: ["reason", "until", "message"])
  func pauseGroupSendsNoReasonConditionOrMessage(_ field: String) async {
    let sent = await firstRequest { $0.pauseGroup("g1") }

    #expect(sent.args[field] == nil)
  }

  @Test func resumeGroupSendsResumeForTheGroup() async {
    let sent = await firstRequest { $0.resumeGroup("g1") }

    #expect(sent.op == "resume")
    #expect(sent.args["group"] == "g1")
  }

  @Test func resumeGroupNamesNoSession() async {
    let sent = await firstRequest { $0.resumeGroup("g1") }

    #expect(sent.args["session"] == nil)
  }

  /// Without a message, sbd resumes each member with the message stored in its own pause.
  @Test(arguments: ["message", "prompt"])
  func resumeGroupSendsNoMessageSoEachMemberGetsItsOwn(_ field: String) async {
    let sent = await firstRequest { $0.resumeGroup("g1") }

    #expect(sent.args[field] == nil)
  }

  @Test func aRefusedGroupResumeShowsSbdsErrorInTheBanner() async {
    let model = offlineModel()
    model.send = { _, _ in throw Refusal(description: "no group named g9") }

    model.resumeGroup("g9")
    await settle { model.actionError != nil }

    #expect(model.actionError == "resume: no group named g9")
  }

  // MARK: A group reply's failed members

  static func report(_ rows: [PauseRow]) throws -> JSON {
    try JSON(encoding: PauseReport(group: "g1", name: "Flags", sessions: rows))
  }

  /// sbd answers a group pause even when every member fails, so the failures come back in its rows.
  @Test func aGroupPauseShowsEachMemberThatFailed() async throws {
    let model = offlineModel()
    let reply = try Self.report([
      PauseRow(session: "s1", name: "cache", result: .paused),
      PauseRow(session: "s2", name: "flags", result: .failed, error: "can't read host h1"),
      PauseRow(session: "s3", name: "docs", result: .skipped),
      PauseRow(session: "s4", name: "api", result: .failed, error: "s4 is a follow-up that hasn't started"),
    ])
    model.send = { _, _ in reply }

    model.pauseGroup("g1")
    await settle { model.actionError != nil }

    #expect(model.actionError == "pause: flags: can't read host h1; api: s4 is a follow-up that hasn't started")
  }

  @Test func aGroupResumeShowsEachMemberThatFailed() async throws {
    let model = offlineModel()
    let reply = try Self.report([PauseRow(session: "s1", name: "cache", result: .failed, error: "worktree is gone")])
    model.send = { _, _ in reply }

    model.resumeGroup("g1")
    await settle { model.actionError != nil }

    #expect(model.actionError == "resume: cache: worktree is gone")
  }

  @Test(arguments: [PauseRow.Result.paused, .alreadyPaused, .skipped, .resumed])
  func aGroupReplyWithoutFailuresClearsTheGroupsEarlierRefusal(_ result: PauseRow.Result) async throws {
    let model = offlineModel()
    model.send = { _, _ in throw APIError("an earlier failure") }
    model.pauseGroup("g1")
    await settle { model.actionError != nil }
    try #require(model.actionError == "pause: an earlier failure")
    let reply = try Self.report([PauseRow(session: "s1", name: "cache", result: result)])
    model.send = { _, _ in reply }

    model.pauseGroup("g1")
    await settle { model.actionError == nil }

    #expect(model.actionError == nil)
  }
}
