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

  // MARK: Requests of one op that act on different things

  enum Fixed: String, CaseIterable {
    case issue, parent

    func request(_ number: Int, prompt: String) -> NewSession {
      switch self {
      case .issue: NewSession(path: "/tmp/r", prompt: prompt, issue: IssueRef(repo: "o/r", number: number))
      case .parent: NewSession(path: "/tmp/r", prompt: prompt, parent: "s\(number)")
      }
    }
  }

  private func refuseStart(_ fixed: Fixed, _ model: BoardModel, _ sbd: FakeSelfDrivingSbd) async throws -> String {
    let banner = try await refuse("new", model, sbd) { model.create(fixed.request(17, prompt: "Fix it")) }
    sbd.reply("new", ["id": "s9new1"])
    return banner
  }

  @Test(arguments: Fixed.allCases)
  func aRefusedStartsBannerStaysAfterAStartForAnotherIssueOrParent(_ fixed: Fixed) async throws {
    let (model, sbd) = board()
    let banner = try await refuseStart(fixed, model, sbd)

    model.create(fixed.request(18, prompt: "Fix it"))
    await drain(model)

    #expect(sbd.count("new") == 2)
    #expect(model.actionError == banner)
  }

  @Test(arguments: Fixed.allCases)
  func aStartWithAnotherPromptClearsTheRefusedStartOfTheSameIssueOrParent(_ fixed: Fixed) async throws {
    let (model, sbd) = board()
    _ = try await refuseStart(fixed, model, sbd)

    model.create(fixed.request(17, prompt: "Fix it another way"))
    await drain(model)

    #expect(sbd.count("new") == 2)
    #expect(model.actionError == nil)
  }

  /// The request that Keep as Conversation and Continue as Chat send.
  private func refuseConversation(_ model: BoardModel, _ sbd: FakeSelfDrivingSbd) async throws -> String {
    let banner = try await refuse("manager", model, sbd) {
      model.performAndSelect("manager", ["new": true, "text": "Continue task 1"])
    }
    sbd.reply("manager", ["id": "s9man1"])
    return banner
  }

  @Test func aRefusedConversationWithATasksPromptStaysAfterABlankNewConversation() async throws {
    let (model, sbd) = board()
    let banner = try await refuseConversation(model, sbd)

    model.openManager(new: true)
    await drain(model)

    #expect(sbd.count("manager") == 2)
    #expect(model.actionError == banner)
  }

  @Test func aConversationWithTheSamePromptClearsTheRefusedOne() async throws {
    let (model, sbd) = board()
    _ = try await refuseConversation(model, sbd)

    model.performAndSelect("manager", ["new": true, "text": "Continue task 1"])
    await drain(model)

    #expect(sbd.count("manager") == 2)
    #expect(model.actionError == nil)
  }

  private static let account = "/Users/me/.claude-work"

  /// Confirms a move of `first` that sbd refuses. sbd then accepts a dry run and a move.
  private func refuseAccountMove(_ model: BoardModel, _ sbd: FakeSelfDrivingSbd) async throws
    -> (banner: String, move: SessionAccountMove)
  {
    let move = SessionAccountMove(
      session: first, name: first, folder: Self.account, title: "", message: "", button: "", stop: true)
    let banner = try await refuse("account-move", model, sbd) { model.confirmAccountMove(move) }
    sbd.reply("account-move", try JSON(encoding: AccountMove(account: Self.account, moved: [first])))
    return (banner, move)
  }

  @Test func aRefusedAccountMovesBannerStaysAfterItsDryRun() async throws {
    let (model, sbd) = board()
    let (banner, _) = try await refuseAccountMove(model, sbd)

    model.requestAccountMove(first, to: Self.account)
    await settle { model.confirmingAccountMove != nil }

    try #require(model.confirmingAccountMove != nil)
    #expect(sbd.sent.value.last { $0.op == "account-move" }?.args["dryRun"] == true)
    #expect(model.actionError == banner)
  }

  @Test func aConfirmedAccountMoveClearsTheRefusedOne() async throws {
    let (model, sbd) = board()
    let (_, move) = try await refuseAccountMove(model, sbd)

    model.confirmAccountMove(move)
    await drain(model)

    #expect(sbd.count("account-move") == 2)
    #expect(model.actionError == nil)
  }

  @Test func aGroupMoveOfTheSameSessionsInAnotherOrderClearsTheRefusedMove() async throws {
    let (model, sbd) = board()
    _ = try await refuse("group-move", model, sbd) { model.moveToGroup([first, second], "g1") }
    // The Board showed the cards in g1 before sbd refused. A refresh puts them back.
    model.apply(.success([needsItem(first), needsItem(second)]), followups: nil)

    try #require(model.moveToGroup([second, first], "g1"))
    await drain(model)

    #expect(sbd.sent.value.last { $0.op == "group-move" }?.args["sessions"] == [.string(second), .string(first)])
    #expect(model.actionError == nil)
  }

  /// A click on option 1 of one Inbox item. Each case names the argument in which the other click differs.
  enum Click: String, CaseIterable {
    case label, message, reviewers, threads, seen

    @MainActor func run(on model: BoardModel, other: Bool = false) {
      switch self {
      case .label:
        model.choose(first, ref: "r", option: 1, action: .send, label: other ? "Fix the checks" : "Merge main")
      case .message:
        model.choose(
          first, ref: "r", option: 1, action: .send, label: "Fix the checks",
          message: other ? "Fix the failing checks." : "Fix the failing Depot CI.")
      case .reviewers:
        model.choose(first, ref: "r", option: 1, action: .requestReview, text: other ? "bob" : "alice,bob")
      case .threads:
        model.choose(
          first, ref: "r", option: 1, action: .addressThreads, label: "Address", threads: other ? [1, 3] : [1, 2],
          seen: [1, 2, 3])
      case .seen:
        model.choose(
          first, ref: "r", option: 1, action: .addressThreads, label: "Address", threads: [1],
          seen: other ? [1, 3] : [1, 2])
      }
    }
  }

  /// Runs the click again, as itself or as the other click, and waits for sbd's answer.
  private func clickAgain(_ click: Click, other: Bool, _ model: BoardModel, _ sbd: FakeSelfDrivingSbd) async throws {
    click.run(on: model, other: other)
    try #require(model.isChoosing(first, option: 1))
    await settle { !model.isChoosing(first, option: 1) }
    try #require(!model.isChoosing(first, option: 1))
    #expect(sbd.count("choose") == 2)
  }

  @Test(arguments: Click.allCases)
  func aRefusedChoicesBannerStaysAfterAnotherChoiceUnderTheSameOption(_ click: Click) async throws {
    let (model, sbd) = board()
    let banner = try await refuse("choose", model, sbd) { click.run(on: model) }

    try await clickAgain(click, other: true, model, sbd)

    #expect(model.actionError == banner)
  }

  @Test(arguments: Click.allCases)
  func theSameChoiceClearsItsRefusal(_ click: Click) async throws {
    let (model, sbd) = board()
    _ = try await refuse("choose", model, sbd) { click.run(on: model) }

    try await clickAgain(click, other: false, model, sbd)

    #expect(model.actionError == nil)
  }

  @Test func aReviewRequestForTheSameReviewersInAnotherOrderClearsItsRefusal() async throws {
    let (model, sbd) = board()
    _ = try await refuse("choose", model, sbd) { Click.reviewers.run(on: model) }

    model.choose(first, ref: "r", option: 1, action: .requestReview, text: "bob,alice")
    await settle { !model.isChoosing(first, option: 1) }

    #expect(sbd.count("choose") == 2)
    #expect(model.actionError == nil)
  }

  @Test func aDeleteOfTheSameSessionsWithoutTheRepeatedOneClearsTheRefusedDelete() async throws {
    let (model, sbd) = board()
    _ = try await refuse("rm-queue", model, sbd) { model.queueRemovals([first, first, second], scope: .work) }

    model.queueRemovals([second, first], scope: .work)
    await drain(model)

    #expect(sbd.count("rm-queue") == 2)
    #expect(model.actionError == nil)
  }

  /// A request that makes or submits one thing, and another one of the same op for the same session or group.
  enum Made: String, CaseIterable {
    case note, link, picks, pickLabel, planRow

    var op: String {
      switch self {
      case .note: "note"
      case .link: "group-link-add"
      case .picks, .pickLabel: "choose"
      case .planRow: "plan-followup"
      }
    }

    @MainActor func run(on model: BoardModel, other: Bool = false) {
      switch self {
      case .note:
        if other {
          model.addNote(first, text: "flag is on in EU", todo: false)
        } else {
          model.addNote(first, text: "tell Alex", todo: true)
        }
      case .link:
        if other {
          model.addGroupLink("g1", url: "https://example.com/design", title: "Design")
        } else {
          model.addGroupLink("g1", url: "https://example.com/rfc", title: "RFC")
        }
      case .picks: model.choose(first, picks: tickedPicks([(other ? 5 : 3): "Merge main"], ref: "r"))
      case .pickLabel: model.choose(first, picks: tickedPicks([2: other ? "Fix the checks" : "Merge main"], ref: "r"))
      case .planRow:
        model.followUp(plan: "p", row: followUpRow(other ? "Add index" : "Operator", number: "2", ref: "2"))
      }
    }
  }

  /// A request and a retry that names the same thing after the card or the plan changed how it shows it.
  enum Renamed: String, CaseIterable {
    case picksTickedInAnotherOrder, planRowWithoutItsNumber

    var op: String { self == .planRowWithoutItsNumber ? "plan-followup" : "choose" }

    @MainActor func run(on model: BoardModel, retry: Bool = false) {
      switch self {
      case .picksTickedInAnotherOrder:
        model.choose(first, picks: tickedPicks(retry ? [3: "B", 1: "A"] : [1: "A", 3: "B"], ref: "r"))
      case .planRowWithoutItsNumber:
        // Two rows had the number 2, so sbd resolves this one by its item.
        model.followUp(plan: "p", row: followUpRow("Docs", number: retry ? nil : "2", ref: "Docs"))
      }
    }
  }

  @Test(arguments: Renamed.allCases)
  func aRetryThatNamesTheSameThingClearsItsRefusal(_ renamed: Renamed) async throws {
    let (model, sbd) = board()
    _ = try await refuse(renamed.op, model, sbd) { renamed.run(on: model) }

    renamed.run(on: model, retry: true)
    await drain(model)

    #expect(sbd.count(renamed.op) == 2)
    #expect(model.actionError == nil)
  }

  @Test(arguments: Made.allCases)
  func aRefusedRequestsBannerStaysAfterAnotherThingIsMade(_ made: Made) async throws {
    let (model, sbd) = board()
    let banner = try await refuse(made.op, model, sbd) { made.run(on: model) }

    made.run(on: model, other: true)
    await drain(model)

    #expect(sbd.count(made.op) == 2)
    #expect(model.actionError == banner)
  }

  @Test(arguments: Made.allCases)
  func theSameRequestClearsItsRefusal(_ made: Made) async throws {
    let (model, sbd) = board()
    _ = try await refuse(made.op, model, sbd) { made.run(on: model) }

    made.run(on: model)
    await drain(model)

    #expect(sbd.count(made.op) == 2)
    #expect(model.actionError == nil)
  }

  /// The banner is read while sbd's reply to the second add is pending.
  @Test(arguments: [true, false])
  func aLinkThatPassesTheAppsCheckKeepsTheBannerOfALinkThatSbdRefused(_ other: Bool) async throws {
    let (model, sbd) = board()
    let banner = try await refuse("group-link-add", model, sbd) { Made.link.run(on: model) }
    sbd.refuse("group-link-add", "refused again")

    Made.link.run(on: model, other: other)
    #expect(model.actionError == banner)
    await settle { model.actionError != banner }

    #expect(model.actionError?.contains("refused again") == true)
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

  /// The banner is read while sbd's reply to the second save is pending.
  @Test(arguments: ["Flag evaluation", "Flags"])
  func aDescriptionThatPassesTheAppsCheckKeepsTheBannerOfARefusedSave(_ retry: String) async throws {
    let (model, sbd) = board()
    let banner = try await refuse("group-describe", model, sbd) {
      model.describeGroup("g1", "Flag evaluation", opened: nil)
    }
    sbd.refuse("group-describe", "refused again")

    model.describeGroup("g1", retry, opened: nil)
    #expect(model.actionError == banner)
    await settle { model.actionError != banner }

    #expect(model.actionError?.contains("refused again") == true)
  }

  @Test func aDraftThatMatchesTheOpenedTextKeepsTheBannerOfARefusedSave() async throws {
    let (model, sbd) = board()
    let banner = try await refuse("group-describe", model, sbd) {
      model.describeGroup("g1", "Flag evaluation", opened: nil)
    }

    #expect(model.describeGroup("g1", "", opened: nil))
    await drain(model)

    #expect(sbd.sent.ops == ["group-describe"])
    #expect(model.actionError == banner)
  }

  @Test func aDraftThatMatchesTheOpenedTextClearsTheGroupsRefusedDescription() throws {
    let (model, sbd) = board()
    _ = try refuseDescription(model, sbd)

    #expect(model.describeGroup("g1", "", opened: nil))

    #expect(sbd.sent.ops.isEmpty)
    #expect(model.actionError == nil)
  }

  @Test func aRefusedDescriptionsBannerStaysAfterAnotherGroupsUnchangedDraft() throws {
    let (model, sbd) = board()
    let banner = try refuseDescription(model, sbd)

    #expect(model.describeGroup("g2", "", opened: nil))

    #expect(sbd.sent.ops.isEmpty)
    #expect(model.actionError == banner)
  }

  @Test func aRefusedSendsBannerStaysAfterAnUnchangedDescriptionDraft() async throws {
    let (model, sbd) = board()
    let banner = try await refuse("send", model, sbd) { model.send(first, "hello") }

    #expect(model.describeGroup("g1", "", opened: nil))

    #expect(model.actionError == banner)
  }

  // MARK: A group chat that is already listed

  /// Refuses `action`'s `chat` request, then lists a chat of g1 and one of g2.
  private func refuseChat(_ model: BoardModel, _ sbd: FakeSelfDrivingSbd, _ action: () -> Void) async throws -> String {
    let banner = try await refuse("chat", model, sbd, action)
    model.apply(
      .success([needsItem(first), chatItem("chat-g1", group: "g1"), chatItem("chat-g2", group: "g2")]), followups: nil)
    return banner
  }

  @Test func openingTheListedChatClearsTheGroupsRefusedChat() async throws {
    let (model, sbd) = board()
    _ = try await refuseChat(model, sbd) { model.openChat("g1") }

    model.openChat("g1")

    #expect(model.selection == "chat-g1")
    #expect(sbd.count("chat") == 1)
    #expect(model.actionError == nil)
  }

  @Test func aRefusedChatsBannerStaysAfterAnotherGroupsListedChatOpens() async throws {
    let (model, sbd) = board()
    let banner = try await refuseChat(model, sbd) { model.openChat("g1") }

    model.openChat("g2")

    #expect(model.selection == "chat-g2")
    #expect(model.actionError == banner)
  }

  @Test func aRefusedNewChatsBannerStaysAfterTheListedChatOpens() async throws {
    let (model, sbd) = board()
    let banner = try await refuseChat(model, sbd) { model.newChat("g1") }

    model.openChat("g1")

    #expect(model.selection == "chat-g1")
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
    Pair(
      "item under the same row number", "plan-followup", ["plan": "p", "row": "2", "item": "Operator"],
      ["plan": "p", "row": "2", "item": "Add index"]),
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
    Pair(
      "issue of new", "new", newSession(NewSession(path: "/a", issue: IssueRef(repo: "o/r", number: 17))),
      newSession(NewSession(path: "/a", issue: IssueRef(repo: "o/r", number: 18)))),
    Pair(
      "new for an issue and for none", "new",
      newSession(NewSession(path: "/a", issue: IssueRef(repo: "o/r", number: 17))), newSession(NewSession(path: "/a"))),
    Pair(
      "parent of new", "new", newSession(NewSession(path: "/a", parent: "p")),
      newSession(NewSession(path: "/a", parent: "q"))),
    Pair(
      "new with a parent and with none", "new", newSession(NewSession(path: "/a", parent: "p")),
      newSession(NewSession(path: "/a"))),
    Pair(
      "account-move after its dry run", "account-move",
      ["sessions": ["a"], "account": "x", "stop": true, "dryRun": true], ["sessions": ["a"], "account": "x"]),
    Pair(
      "a dry run of other sessions", "account-move", ["sessions": ["a"], "account": "x", "dryRun": true],
      ["sessions": ["b"], "account": "x", "dryRun": true]),
    Pair("manager with another text", "manager", ["new": true, "text": "x"], ["new": true, "text": "y"]),
    Pair(
      "a new Manager conversation with a prompt and a blank one", "manager", ["new": true, "text": "x"],
      ["new": true]),
    Pair("a blank new Manager conversation and the latest one", "manager", ["new": true], [:]),
    Pair(
      "part of the targets", "rm-queue", BoardModel.queueRequest(["a", "b"], scope: .work),
      BoardModel.queueRequest(["a"], scope: .work)),
    Pair(
      "the same sessions moved to another group in another order", "group-move",
      ["sessions": ["a", "b"], "group": "g"], ["sessions": ["b", "a"], "group": "h"]),
    Pair("an argument that UserAction doesn't know", "op", ["unknown": "a"], ["unknown": "b"]),
    Pair("a new Manager conversation and the latest one", "manager", ["new": true, "text": "x"], [:]),
    Pair("a new group chat and the latest one", "chat", ["group": "g", "new": true], ["group": "g"]),
    Pair("two ops without a target", "operator-chat", [:], [:], otherOp: "operator-clear"),
    Pair("session of choose", "choose", click(.send), click(.send, ["session": "b"])),
    Pair("action of choose", "choose", click(.send), click(.merge)),
    Pair(
      "label of choose", "choose", click(.send, ["label": "Merge main"]), click(.send, ["label": "Fix the checks"])),
    Pair(
      "message of choose", "choose", click(.send, ["label": "Fix", "message": "Fix Depot CI."]),
      click(.send, ["label": "Fix", "message": "Fix the checks."])),
    Pair(
      "message of a pick of choose", "choose",
      ["session": "a", "ref": "r", "options": ["2"], "labels": ["Fix"], "messages": ["Fix Depot CI."]],
      ["session": "a", "ref": "r", "options": ["2"], "labels": ["Fix"], "messages": ["Fix the checks."]]),
    Pair("choose with a label and without", "choose", click(.send, ["label": "Merge main"]), click(.send)),
    Pair(
      "reviewers of choose", "choose", click(.requestReview, ["text": "alice,bob"]),
      click(.requestReview, ["text": "bob"])),
    Pair("reply text of choose", "choose", click(.reply, ["text": "x"]), click(.reply, ["text": "y"])),
    Pair(
      "reply text of choose with its words in another order", "choose", click(.reply, ["text": "a,b"]),
      click(.reply, ["text": "b,a"])),
    Pair(
      "label of a pick of choose", "choose",
      ["session": "a", "ref": "r", "options": ["2"], "labels": ["Merge main"]],
      ["session": "a", "ref": "r", "options": ["2"], "labels": ["Fix the checks"]]),
    Pair(
      "choose of picks with labels and without", "choose",
      ["session": "a", "ref": "r", "options": ["2"], "labels": ["Merge main"]],
      ["session": "a", "ref": "r", "options": ["2"]]),
    Pair(
      "Slack thread of a chosen pause", "choose", click(.pause, ["text": "https://x.slack.com/archives/C1/p1"]),
      click(.pause, ["text": "https://x.slack.com/archives/C1/p2"])),
    Pair(
      "threads of choose", "choose", click(.addressThreads, ["threads": ["1", "2"], "seen": ["1", "2", "3"]]),
      click(.addressThreads, ["threads": ["1", "3"], "seen": ["1", "2", "3"]])),
    Pair(
      "seen threads of choose", "choose", click(.addressThreads, ["threads": ["1"], "seen": ["1", "2"]]),
      click(.addressThreads, ["threads": ["1"], "seen": ["1", "3"]])),
    Pair(
      "choose with threads and without", "choose", click(.addressThreads, ["threads": ["1"], "seen": ["1"]]),
      click(.addressThreads)),
    Pair("one option and picks of choose", "choose", click(.send), ["session": "a", "ref": "r", "options": ["1"]]),
    Pair(
      "a repeated target and two targets", "rm-queue", BoardModel.queueRequest(["a", "a"], scope: .work),
      BoardModel.queueRequest(["a", "b"], scope: .work)),
    Pair(
      "a repeated session and two sessions", "group-move", ["sessions": ["a", "a"], "group": "g"],
      ["sessions": ["a", "b"], "group": "g"]),
    Pair("sessions that are not ids", "rm-cancel", ["sessions": [1, 1]], ["sessions": [1, 2]]),
    Pair(
      "choose with other picks", "choose", ["session": "a", "ref": "r", "options": ["1"]],
      ["session": "a", "ref": "r", "options": ["1", "2"]]),
    Pair(
      "choose with one other pick", "choose", ["session": "a", "ref": "r", "options": ["3"]],
      ["session": "a", "ref": "r", "options": ["5"]]),
    Pair(
      "text of note", "note", ["session": "a", "text": "x", "kind": "note"],
      ["session": "a", "text": "y", "kind": "note"]),
    Pair(
      "kind of note", "note", ["session": "a", "text": "x", "kind": "todo"],
      ["session": "a", "text": "x", "kind": "note"]),
    Pair("session of note", "note", ["session": "a", "text": "x"], ["session": "b", "text": "x"]),
    Pair(
      "url of group-link-add", "group-link-add", ["group": "g", "url": "https://example.com/a"],
      ["group": "g", "url": "https://example.com/b"]),
    Pair(
      "group of group-link-add", "group-link-add", ["group": "g", "url": "https://example.com/a"],
      ["group": "h", "url": "https://example.com/a"]),
  ]

  /// A click on option 1 of the item `r` of session `a`, with `more` on top.
  private nonisolated static func click(_ action: TriageAction, _ more: [String: JSON] = [:]) -> [String: JSON] {
    let args: [String: JSON] = ["session": "a", "ref": "r", "option": "1", "action": .string(action.rawValue)]
    return args.merging(more) { $1 }
  }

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
      "group-move of the same sessions in another order", "group-move", ["sessions": ["a", "b"], "group": "g"],
      ["sessions": ["b", "a"], "group": "g"]),
    Pair(
      "rm-cancel of the same sessions in another order", "rm-cancel", ["sessions": ["a", "b"]],
      ["sessions": ["b", "a"]]),
    Pair(
      "rm-queue of the same targets in another order", "rm-queue", BoardModel.queueRequest(["a", "b"], scope: .work),
      BoardModel.queueRequest(["b", "a"], scope: .work)),
    Pair(
      "choose with the same picks in another order", "choose", ["session": "a", "ref": "r", "options": ["1", "2"]],
      ["session": "a", "ref": "r", "options": ["2", "1"]]),
    Pair(
      "choose with a repeated pick", "choose", ["session": "a", "ref": "r", "options": ["1", "2", "1"]],
      ["session": "a", "ref": "r", "options": ["1", "2"]]),
    Pair(
      "note by another author from another place", "note", ["session": "a", "text": "x", "kind": "todo", "by": "you"],
      ["session": "a", "text": "x", "kind": "todo", "by": "manager", "place": "inbox"]),
    Pair(
      "group-link-add with another title", "group-link-add",
      ["group": "g", "url": "https://example.com/a", "title": "x", "by": "you"],
      ["group": "g", "url": "https://example.com/a", "by": "you"]),
    Pair(
      "group-link-approve of a link whose title changed", "group-link-approve",
      ["group": "g", "link": "l", "url": "https://example.com/a", "title": "x"],
      ["group": "g", "link": "l", "url": "https://example.com/a", "title": "y"]),
    Pair(
      "schedule paused and not", "pause-schedule", ["schedule": "a", "paused": true],
      ["schedule": "a", "paused": false]),
    Pair(
      "parent set and cleared", "parent", ["session": "a", "parent": "p"],
      ["session": "a", "clear": true, "from": "p"]),
    Pair("follow-up started in another checkout", "followup-start", ["session": "a"], ["session": "a", "path": "/x"]),
    Pair(
      "account-move dry run for another account", "account-move",
      ["sessions": ["a"], "account": "x", "stop": true, "dryRun": true],
      ["sessions": ["a"], "account": "y", "stop": true, "dryRun": true]),
    Pair(
      "account-move with and without stop", "account-move", ["sessions": ["a"], "account": "x", "stop": true],
      ["sessions": ["a"], "account": "x"]),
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
    Pair("manager with the same text", "manager", ["new": true, "text": "x"], ["new": true, "text": "x"]),
    Pair("a blank new Manager conversation twice", "manager", ["new": true], ["new": true]),
    Pair("group-add with another name", "group-add", ["name": "x"], ["name": "y"]),
    Pair(
      "new for the same issue and parent with other fields", "new",
      newSession(
        NewSession(path: "/a", name: "x", prompt: "do x", parent: "p", issue: IssueRef(repo: "o/r", number: 17))),
      newSession(
        NewSession(
          path: "/a", name: "y", prompt: "do y", parent: "p", group: "g", issue: IssueRef(repo: "o/r", number: 17)))),
    Pair(
      "new with other fields", "new", newSession(NewSession(path: "/a", name: "x", prompt: "do x", group: "g")),
      newSession(NewSession(path: "/a", branch: "y", name: "y", account: "work", planMode: true))),
    Pair(
      "followup-add with another prompt", "followup-add",
      ["repository": "o/r", "branch": "x", "prompt": "a", "title": "a"],
      ["repository": "o/r", "branch": "x", "prompt": "b", "title": "b", "manualMode": true]),
    Pair(
      "choose of the same button from another place", "choose",
      click(.requestReview, ["label": "Request review", "text": "alice,bob"]),
      click(.requestReview, ["label": "Request review", "text": "alice,bob", "place": "inbox"])),
    Pair(
      "choose of the same labeled picks", "choose",
      ["session": "a", "ref": "r", "options": ["1", "3"], "labels": ["Merge main", "Fix the checks"]],
      ["session": "a", "ref": "r", "options": ["1", "3"], "labels": ["Merge main", "Fix the checks"]]),
    Pair(
      "reviewers of choose in another order", "choose", click(.requestReview, ["text": "alice,bob"]),
      click(.requestReview, ["text": "bob,alice"])),
    Pair(
      "reviewers of choose with a repeated one", "choose", click(.requestReview, ["text": "alice,bob"]),
      click(.requestReview, ["text": "bob, alice,bob"])),
    Pair(
      "choose of the same threads", "choose", click(.addressThreads, ["threads": ["1", "2"], "seen": ["1", "2"]]),
      click(.addressThreads, ["threads": ["1", "2"], "seen": ["1", "2"]])),
    Pair(
      "rm-queue with a repeated target", "rm-queue", BoardModel.queueRequest(["a", "a", "b"], scope: .work),
      BoardModel.queueRequest(["b", "a"], scope: .work)),
    Pair(
      "rm-queue with a repeated target in the retry", "rm-queue", BoardModel.queueRequest(["a", "b"], scope: .work),
      BoardModel.queueRequest(["b", "a", "b"], scope: .work)),
    Pair(
      "group-move with a repeated session", "group-move", ["sessions": ["a", "a", "b"], "group": "g"],
      ["sessions": ["b", "a"], "group": "g"]),
    Pair("rm-cancel with a repeated session", "rm-cancel", ["sessions": ["a", "a"]], ["sessions": ["a"]]),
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
