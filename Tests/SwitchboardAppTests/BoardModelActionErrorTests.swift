import AppKit
import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let first = "seb4ec"
private let second = "s3k9ap"
private let undoable = "s23456"

/// The error banner stays until the user dismisses it or the action that failed succeeds. Each test makes its banner
/// with a real refusal, because an error that a test writes to `actionError` belongs to no action.
@MainActor
@Suite struct BoardModelActionErrorTests {
  private func board() -> (BoardModel, FakeSelfDrivingSbd) {
    let model = appliedModel([needsItem(first), needsItem(second), undoSession(undoable, notBefore: 10_000)])
    model.groups = ["g1", "g2"].map { group($0, []) }
    let sbd = FakeSelfDrivingSbd()
    model.send = sbd.send
    return (model, sbd)
  }

  /// Makes sbd refuse `op` while `action` runs, waits for the banner, and returns its text.
  private func refuse(_ op: String, _ model: BoardModel, _ sbd: FakeSelfDrivingSbd, _ action: () -> Void) async throws
    -> String
  {
    sbd.refuse(op, "refused")
    action()
    await settle { model.actionError != nil }
    sbd.reply(op, .null)
    let banner = try #require(model.actionError)
    #expect(banner.contains("refused"))
    return banner
  }

  /// Waits until each request on the action queue ended and the main actor handled its answer.
  private func drain(_ model: BoardModel) async {
    model.worker.sync {}
    await Task { @MainActor in }.value
  }

  // MARK: Another action's success

  enum Unrelated: String, CaseIterable {
    case sendToAnotherSession, mergeOfTheSameSession, cardAnswer, deleteOfAnotherSession, undoOfADelete, newGroup

    var op: String {
      switch self {
      case .sendToAnotherSession: "send"
      case .mergeOfTheSameSession: "merge"
      case .cardAnswer: "answer"
      case .deleteOfAnotherSession: "rm-queue"
      case .undoOfADelete: "rm-cancel"
      case .newGroup: "group-add"
      }
    }

    @MainActor func run(on model: BoardModel) throws {
      switch self {
      case .sendToAnotherSession: model.send(second, "hello")
      case .mergeOfTheSameSession: model.merge(first)
      case .cardAnswer: model.answer(try permissionCard(1, session: first), behavior: "allow")
      case .deleteOfAnotherSession: model.deleteSession(needsItem(second))
      case .undoOfADelete: model.undoRemovals(now: 5_000)
      case .newGroup:
        model.namingGroup = true
        model.createGroup("Flags")
      }
    }

    @MainActor func isPending(on model: BoardModel) -> Bool {
      switch self {
      case .sendToAnotherSession: !model.sending.isEmpty
      case .mergeOfTheSameSession: !model.merging.isEmpty
      case .cardAnswer: !model.answering.isEmpty
      case .deleteOfAnotherSession: !model.deleting.isEmpty
      case .undoOfADelete: !model.answeringRemovals.isEmpty
      case .newGroup: model.namingGroup
      }
    }
  }

  @Test(arguments: Unrelated.allCases)
  func aRefusedSendsBannerStaysAfterAnotherActionSucceeds(_ other: Unrelated) async throws {
    let (model, sbd) = board()
    let banner = try await refuse("send", model, sbd) { model.send(first, "hello") }
    let before = sbd.sent.ops.count

    try other.run(on: model)
    try #require(other.isPending(on: model))
    await settle { !other.isPending(on: model) }

    #expect(!other.isPending(on: model))
    #expect(sbd.sent.ops.dropFirst(before).contains(other.op))
    #expect(model.actionError == banner)
  }

  @Test func aRefusedDeletesBannerStaysAfterAnotherSessionsDelete() async throws {
    let (model, sbd) = board()
    let banner = try await refuse("rm-queue", model, sbd) { model.deleteSession(needsItem(first)) }

    model.deleteSession(needsItem(second))
    await settle { model.deleting.isEmpty }

    #expect(sbd.sent.queues.count == 2)
    #expect(model.actionError == banner)
  }

  // MARK: The same action's success

  @Test func aSendWithAnotherTextClearsTheSessionsRefusedSend() async throws {
    let (model, sbd) = board()
    _ = try await refuse("send", model, sbd) { model.send(first, "hello") }

    model.send(first, "hello again")
    await settle { model.sending.isEmpty }

    #expect(model.actionError == nil)
  }

  @Test func aSendWithoutTheItemsRefClearsTheRefusedReplyToTheItem() async throws {
    let (model, sbd) = board()
    _ = try await refuse("send", model, sbd) { model.send(first, "hello", ref: "summary:1") }

    model.send(first, "hello")
    await settle { model.sending.isEmpty }

    #expect(model.actionError == nil)
  }

  @Test func aNewGroupWithAnotherNameClearsTheRefusedOne() async throws {
    let (model, sbd) = board()
    _ = try await refuse("group-add", model, sbd) { model.createGroup("Flags") }

    model.createGroup("Flags 2")
    await drain(model)

    #expect(model.actionError == nil)
  }

  @Test func aRefusedNewGroupsBannerStaysAfterASend() async throws {
    let (model, sbd) = board()
    let banner = try await refuse("group-add", model, sbd) { model.createGroup("Flags") }

    model.send(first, "hello")
    await settle { model.sending.isEmpty }

    #expect(sbd.sent.ops.contains("send"))
    #expect(model.actionError == banner)
  }

  @Test func aRetriedDeleteClearsTheSessionsRefusedDelete() async throws {
    let (model, sbd) = board()
    _ = try await refuse("rm-queue", model, sbd) { model.deleteSession(needsItem(first)) }

    model.deleteSession(needsItem(first), resolve: ["n1"])
    await settle { model.deleting.isEmpty }

    #expect(model.actionError == nil)
  }

  // MARK: An error in an accepted request's answer

  /// sbd accepts an `rm-queue` that skips a session, and the answer names the session.
  private func skipDelete(_ model: BoardModel, _ sbd: FakeSelfDrivingSbd) async throws -> String {
    let skipped = try JSON(
      encoding: RemovalQueued(queued: [], skipped: [.init(id: first, name: first, reason: "it is working")]))
    sbd.reply("rm-queue", skipped)
    model.deleteSession(needsItem(first))
    await settle { model.deleting.isEmpty }
    sbd.reply("rm-queue", .null)
    let banner = try #require(model.actionError)
    #expect(banner.contains("it is working"))
    return banner
  }

  @Test func aSkippedDeletesBannerStaysAfterAnotherSessionsDelete() async throws {
    let (model, sbd) = board()
    let banner = try await skipDelete(model, sbd)

    model.deleteSession(needsItem(second))
    await settle { model.deleting.isEmpty }

    #expect(sbd.sent.queues.count == 2)
    #expect(model.actionError == banner)
  }

  @Test func aRetriedDeleteClearsTheSessionsSkippedDelete() async throws {
    let (model, sbd) = board()
    _ = try await skipDelete(model, sbd)

    model.deleteSession(needsItem(first))
    await settle { model.deleting.isEmpty }

    #expect(model.actionError == nil)
  }

  /// Pauses g1 with a member that fails. sbd accepts such a pause.
  private func pauseWithAFailedMember(_ model: BoardModel, _ sbd: FakeSelfDrivingSbd) async throws -> String {
    let report = try BoardModelPauseTests.report([
      PauseRow(session: first, name: "cache", result: .failed, error: "can't read host h1")
    ])
    sbd.reply("pause", report)
    model.pauseGroup("g1")
    await drain(model)
    sbd.reply("pause", .null)
    let banner = try #require(model.actionError)
    #expect(banner == "pause: cache: can't read host h1")
    return banner
  }

  @Test func aGroupPausesFailedMemberStaysAfterAnotherGroupsPause() async throws {
    let (model, sbd) = board()
    let banner = try await pauseWithAFailedMember(model, sbd)

    model.pauseGroup("g2")
    await drain(model)

    #expect(sbd.count("pause") == 2)
    #expect(model.actionError == banner)
  }

  @Test func aCleanRetryOfTheGroupPauseClearsItsFailedMember() async throws {
    let (model, sbd) = board()
    _ = try await pauseWithAFailedMember(model, sbd)

    model.pauseGroup("g1")
    await drain(model)

    #expect(model.actionError == nil)
  }

  // MARK: A newer error

  @Test func anErrorWithoutAnActionStaysAfterTheOlderActionSucceeds() async throws {
    let (model, sbd) = board()
    _ = try await refuse("send", model, sbd) { model.send(first, "hello") }
    model.actionError = "Switchboard can't open x"

    model.send(first, "hello")
    await settle { model.sending.isEmpty }

    #expect(sbd.count("send") == 2)
    #expect(model.actionError == "Switchboard can't open x")
  }

  @Test func anotherActionsNewerErrorStaysAfterTheOlderActionSucceeds() async throws {
    let (model, sbd) = board()
    _ = try await refuse("send", model, sbd) { model.send(first, "hello") }
    sbd.refuse("merge", "the checks fail")
    model.merge(first)
    await settle { model.merging.isEmpty }
    try #require(model.actionError == "merge: the checks fail")

    model.send(first, "hello")
    await settle { model.sending.isEmpty }

    #expect(sbd.count("send") == 2)
    #expect(model.actionError == "merge: the checks fail")
  }

  // MARK: Text that the app refuses before it sends a request

  private func refuseDescription(_ model: BoardModel, _ sbd: FakeSelfDrivingSbd) throws -> String {
    let long = String(repeating: "a", count: SessionGroup.descriptionLimit + 1)
    #expect(!model.describeGroup("g1", long, opened: nil))
    #expect(sbd.sent.ops.isEmpty)
    return try #require(model.actionError)
  }

  @Test func aValidDescriptionClearsTheGroupsRefusedOne() async throws {
    let (model, sbd) = board()
    _ = try refuseDescription(model, sbd)

    model.describeGroup("g1", "Flag evaluation", opened: nil)
    await drain(model)

    #expect(model.actionError == nil)
  }

  @Test func aRefusedDescriptionsBannerStaysAfterAnotherGroupsDescription() async throws {
    let (model, sbd) = board()
    let banner = try refuseDescription(model, sbd)

    model.describeGroup("g2", "Flag evaluation", opened: nil)
    await drain(model)

    #expect(sbd.sent.ops == ["group-describe"])
    #expect(model.actionError == banner)
  }

  @Test(arguments: [(url: "not a link", title: ""), (url: "ftp://example.com/a", title: "Runbook")])
  func aValidLinkClearsTheGroupsRefusedOne(_ link: (url: String, title: String)) async throws {
    let (model, sbd) = board()
    model.addGroupLink("g1", url: link.url, title: link.title)
    try #require(model.actionError != nil)
    #expect(sbd.sent.ops.isEmpty)

    model.addGroupLink("g1", url: "https://example.com/a", title: "Design")
    await drain(model)

    #expect(sbd.sent.ops == ["group-link-add"])
    #expect(model.actionError == nil)
  }

  @Test func aRefusedLinksBannerStaysAfterAnotherGroupsLink() async throws {
    let (model, sbd) = board()
    model.addGroupLink("g1", url: "not a link", title: "")
    let banner = try #require(model.actionError)

    model.addGroupLink("g2", url: "https://example.com/a", title: "")
    await drain(model)

    #expect(sbd.sent.ops == ["group-link-add"])
    #expect(model.actionError == banner)
  }

  // MARK: Links to a session

  enum LinkPath: String, CaseIterable {
    case inApp, external, operatorTask

    @MainActor func open(_ id: String, on model: BoardModel) {
      let url = URL(string: "switchboard://session/\(id)")!
      switch self {
      case .inApp: _ = model.openSessionLink(url)
      case .external: model.openExternalLink(url)
      case .operatorTask: model.openTaskSession(id)
      }
    }

    /// Opens a session that sbd never lists, and returns the error.
    @MainActor func fail(on model: BoardModel) throws -> String {
      open(first, on: model)
      // An external link gives up only after some refreshes don't list the session.
      for _ in 0..<10 where model.actionError == nil {
        model.apply(.success([needsItem(second)]), followups: nil)
      }
      return try #require(model.actionError)
    }
  }

  @Test(arguments: LinkPath.allCases, LinkPath.allCases)
  func openingTheSessionClearsItsLinksError(_ failed: LinkPath, _ opened: LinkPath) throws {
    let model = appliedModel([needsItem(second)])
    _ = try failed.fail(on: model)
    model.apply(.success([needsItem(first), needsItem(second)]), followups: nil)

    opened.open(first, on: model)

    #expect(model.selection == first)
    #expect(model.actionError == nil)
  }

  @Test(arguments: LinkPath.allCases, LinkPath.allCases)
  func openingAnotherSessionKeepsTheLinksError(_ failed: LinkPath, _ opened: LinkPath) throws {
    let model = appliedModel([needsItem(second)])
    let banner = try failed.fail(on: model)

    opened.open(second, on: model)

    #expect(model.selection == second)
    #expect(model.actionError == banner)
  }

  @Test(arguments: LinkPath.allCases)
  func anExternalLinkThatWaitsForARefreshClearsTheSessionsLinkError(_ failed: LinkPath) throws {
    let model = appliedModel([needsItem(second)])
    let banner = try failed.fail(on: model)
    LinkPath.external.open(first, on: model)
    try #require(model.pendingFocus == .id(first))
    #expect(model.actionError == banner)

    model.apply(.success([needsItem(first), needsItem(second)]), followups: nil)

    #expect(model.selection == first)
    #expect(model.actionError == nil)
  }

  @Test func aTaskSessionThatIsBackClearsTheErrorOfItsRemoval() throws {
    let model = appliedModel([removalSession(first, .running)])
    model.openTaskSession(first)
    try #require(model.actionError?.contains("being removed") == true)
    model.apply(.success([needsItem(first)]), followups: nil)

    model.openTaskSession(first)

    #expect(model.selection == first)
    #expect(model.actionError == nil)
  }

  // MARK: Pause until a Slack reply

  /// The sheet sends its `pause` without `perform`.
  private func pauseUntilReply(_ id: String, _ model: BoardModel) async throws {
    let paused = Counter()
    model.sendCancellable = { _, _, _ in
      paused.increment()
      return .null
    }
    model.openPauseUntilReply(id)
    model.submitPauseUntilReply("https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100")
    await settle { model.pausingUntilReply == nil }
    try #require(paused.value == 1 && model.pausingUntilReply == nil)
  }

  @Test func aPauseUntilAReplyClearsTheSessionsRefusedPause() async throws {
    let (model, sbd) = board()
    _ = try await refuse("pause", model, sbd) { model.pause(first) }

    try await pauseUntilReply(first, model)

    #expect(model.actionError == nil)
  }

  @Test func aRefusedPausesBannerStaysAfterAnotherSessionsPauseUntilAReply() async throws {
    let (model, sbd) = board()
    let banner = try await refuse("pause", model, sbd) { model.pause(first) }

    try await pauseUntilReply(second, model)

    #expect(model.actionError == banner)
  }

  // MARK: Reviewing an extension from its tab

  /// Reviews an extension that can't show its sheet, because sbd refuses the read or lists no such extension.
  private func failReview(_ model: BoardModel, _ sbd: FakeSelfDrivingSbd, refused: Bool) async throws -> String {
    sbd.reply("extensions", [])
    if refused { sbd.refuse("extensions", "refused") }
    model.reviewExtensionOfTab(SampleExtension.id)
    await settle { model.actionError != nil }
    sbd.reply("extensions", [])
    return try #require(model.actionError)
  }

  @Test(arguments: [true, false])
  func anExtensionReviewsErrorStaysAfterABackgroundRead(_ refused: Bool) async throws {
    let (model, sbd) = board()
    let banner = try await failReview(model, sbd, refused: refused)
    let read = Counter()

    model.loadExtensions(then: { read.increment() })
    await settle { read.value > 0 }

    #expect(read.value == 1)
    #expect(model.actionError == banner)
  }

  @Test(arguments: [true, false])
  func anExtensionReviewThatOpensClearsItsError(_ refused: Bool) async throws {
    let (model, sbd) = board()
    _ = try await failReview(model, sbd, refused: refused)
    let installed = try JSON(encoding: [SampleExtension.info(state: .needsApproval)])
    sbd.reply("extensions", installed)

    model.reviewExtensionOfTab(SampleExtension.id)
    await settle { model.extensions.review != nil }

    #expect(model.extensions.review != nil)
    #expect(model.actionError == nil)
  }

  // MARK: Which requests are the same action

  struct Pair: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let a: UserAction
    let b: UserAction

    init(_ name: String, _ op: String, _ a: [String: JSON], _ b: [String: JSON], otherOp: String? = nil) {
      testDescription = name
      self.a = UserAction(op, a)
      self.b = UserAction(otherOp ?? op, b)
    }
  }

  private nonisolated static func newSession(_ session: NewSession) -> [String: JSON] {
    (try? JSON(encoding: session).object) ?? [:]
  }

  nonisolated static let different: [Pair] = [
    Pair("session", "send", ["session": "a"], ["session": "b"]),
    Pair("op", "pause", ["session": "a"], ["session": "a"], otherOp: "resume"),
    Pair("session or group of one id", "pause", ["session": "a"], ["group": "a"]),
    Pair(
      "sessions of group-move", "group-move", ["sessions": ["a"], "group": "g"], ["sessions": ["b"], "group": "g"]),
    Pair("group of group-move", "group-move", ["sessions": ["a"], "group": "g"], ["sessions": ["a"], "group": "h"]),
    Pair("sessions of rm-cancel", "rm-cancel", ["sessions": ["a"]], ["sessions": ["b"]]),
    Pair("part of the sessions", "rm-cancel", ["sessions": ["a", "b"]], ["sessions": ["a"]]),
    Pair(
      "sessions of account-move", "account-move", ["sessions": ["a"], "account": "x"],
      ["sessions": ["b"], "account": "x"]),
    Pair(
      "targets of rm-plan", "rm-plan", BoardModel.planRequest(["a"], scope: .work),
      BoardModel.planRequest(["b"], scope: .work)),
    Pair(
      "targets of rm-queue", "rm-queue", BoardModel.queueRequest(["a"], scope: .work),
      BoardModel.queueRequest(["b"], scope: .work)),
    Pair("group", "group-rm", ["group": "g"], ["group": "h"]),
    Pair("doc of plan-attach", "plan-attach", ["group": "g", "doc": "x"], ["group": "g", "doc": "y"]),
    Pair("group of plan-attach", "plan-attach", ["group": "g", "doc": "x"], ["group": "h", "doc": "x"]),
    Pair("plan", "plan-followup", ["plan": "p", "row": "1"], ["plan": "q", "row": "1"]),
    Pair("row", "plan-followup", ["plan": "p", "row": "1"], ["plan": "p", "row": "2"]),
    Pair("note", "resolve-note", ["session": "a", "note": "n"], ["session": "a", "note": "m"]),
    Pair("link of a session", "link-rm", ["session": "a", "link": "l"], ["session": "a", "link": "m"]),
    Pair("link of a group", "group-link-rm", ["group": "g", "link": "l"], ["group": "g", "link": "m"]),
    Pair(
      "ref of choose", "choose", ["session": "a", "ref": "r", "option": "1"],
      ["session": "a", "ref": "s", "option": "1"]),
    Pair(
      "option of choose", "choose", ["session": "a", "ref": "r", "option": "1"],
      ["session": "a", "ref": "r", "option": "2"]),
    Pair("card", "answer", ["session": "a", "card": 1], ["session": "a", "card": 2]),
    Pair("schedule", "run-schedule", ["schedule": "a"], ["schedule": "b"]),
    Pair("proposal", "plan-apply", ["proposal": "a"], ["proposal": "b"]),
    Pair("accepted suggestion", "group-suggest", ["accept": "a"], ["accept": "b"]),
    Pair("declined suggestion", "group-suggest", ["decline": "a"], ["decline": "b"]),
    Pair("issue", "issues-dismiss", ["issue": "o/r#1"], ["issue": "o/r#2"]),
    Pair("notice", "removal-notice-dismiss", ["id": 1], ["id": 2]),
    Pair("added server", "manager-mcp", mcp(.add("x")), mcp(.add("y"))),
    Pair("removed server", "manager-mcp", mcp(.remove("x")), mcp(.remove("y"))),
    Pair("one or all servers", "manager-mcp", mcp(.add("x")), mcp(.all)),
    Pair("session of the servers", "manager-mcp", mcp(.all), mcp(.all, session: "b")),
    Pair("path of new", "new", newSession(NewSession(path: "/a")), newSession(NewSession(path: "/b"))),
    Pair(
      "host of new", "new", newSession(NewSession(path: "/a")), newSession(NewSession(path: "/a", host: "devbox"))),
    Pair(
      "repository of followup-add", "followup-add", ["repository": "o/r", "branch": "x"],
      ["repository": "o/s", "branch": "x"]),
    Pair(
      "branch of followup-add", "followup-add", ["repository": "o/r", "branch": "x"],
      ["repository": "o/r", "branch": "y"]),
    Pair("an argument that UserAction doesn't know", "op", ["unknown": "a"], ["unknown": "b"]),
    Pair("a new Manager conversation and the latest one", "manager", ["new": true, "text": "x"], [:]),
    Pair("a new group chat and the latest one", "chat", ["group": "g", "new": true], ["group": "g"]),
    Pair("two ops without a target", "operator-chat", [:], [:], otherOp: "operator-clear"),
  ]

  private nonisolated static func mcp(_ change: BoardModel.MCPChange, session: String = "a") -> [String: JSON] {
    change.args.merging(["session": .string(session)]) { $1 }
  }

  nonisolated static let same: [Pair] = [
    Pair(
      "send with another text, place, and ref", "send",
      ["session": "a", "text": "hello", "via": "inbox", "ref": "summary:1"],
      ["session": "a", "text": "hello again", "via": "field"]),
    Pair(
      "pause with a time and a place", "pause", ["session": "a"],
      ["session": "a", "until": "2027-01-15T08:00:00Z", "place": "inbox"]),
    Pair("rename to another name", "rename", ["session": "a", "name": "x"], ["session": "a", "name": "y"]),
    Pair(
      "rm-queue with another scope and resolved to-dos", "rm-queue", BoardModel.queueRequest(["a"], scope: .done),
      BoardModel.queueRequest(["a"], scope: .work, resolve: ["n"])),
    Pair("done on and off", "done", ["session": "a", "done": true], ["session": "a", "done": false]),
    Pair("shell open and closed", "shell", ["session": "a", "open": true], ["session": "a", "open": false]),
    Pair(
      "group account set and cleared", "group-account", ["group": "g", "account": "x"],
      ["group": "g", "clear": true]),
    Pair(
      "group description set and cleared", "group-describe", ["group": "g", "text": "x", "by": "you"],
      ["group": "g", "clear": true]),
    Pair(
      "group-move of the same sessions", "group-move", ["sessions": ["a", "b"], "group": "g"],
      ["sessions": ["a", "b"], "group": "g"]),
    Pair(
      "choose with other picks", "choose", ["session": "a", "ref": "r", "options": ["1"]],
      ["session": "a", "ref": "r", "options": ["1", "2"]]),
    Pair(
      "schedule paused and not", "pause-schedule", ["schedule": "a", "paused": true],
      ["schedule": "a", "paused": false]),
    Pair(
      "parent set and cleared", "parent", ["session": "a", "parent": "p"],
      ["session": "a", "clear": true, "from": "p"]),
    Pair("follow-up started in another checkout", "followup-start", ["session": "a"], ["session": "a", "path": "/x"]),
    Pair(
      "account-move after its dry run", "account-move",
      ["sessions": ["a"], "account": "x", "stop": true, "dryRun": true], ["sessions": ["a"], "account": "x"]),
    Pair(
      "rm without the branch", "rm", ["session": "a", "worktree": true, "branch": true],
      ["session": "a", "worktree": true, "branch": false, "only_saved_files": true]),
    Pair(
      "a restore without its command", "restore", ["session": "a", "skipCommand": false],
      ["session": "a", "skipCommand": true]),
    Pair("ack undone", "ack", ["session": "a"], ["session": "a", "undo": true]),
    Pair("all servers and no servers", "manager-mcp", mcp(.all), mcp(.none)),
    Pair("account-use of another account", "account-use", ["account": "x"], ["account": "y"]),
    Pair("account-move without sessions", "account-move", ["account": "x"], ["account": "y"]),
    Pair("operator-chat", "operator-chat", [:], [:]),
    Pair("manager with another text", "manager", ["new": true, "text": "x"], ["new": true, "text": "y"]),
    Pair("group-add with another name", "group-add", ["name": "x"], ["name": "y"]),
    Pair(
      "new with other fields", "new", newSession(NewSession(path: "/a", name: "x", prompt: "do x", group: "g")),
      newSession(NewSession(path: "/a", branch: "y", name: "y", account: "work", planMode: true))),
    Pair(
      "followup-add with another prompt", "followup-add",
      ["repository": "o/r", "branch": "x", "prompt": "a", "title": "a"],
      ["repository": "o/r", "branch": "x", "prompt": "b", "title": "b", "manualMode": true]),
  ]

  @Test(arguments: different)
  func requestsThatActOnDifferentThingsAreDifferentActions(_ pair: Pair) {
    #expect(pair.a != pair.b)
  }

  @Test(arguments: same)
  func aRequestAndItsRetryAreTheSameAction(_ pair: Pair) {
    #expect(pair.a == pair.b)
  }
}
