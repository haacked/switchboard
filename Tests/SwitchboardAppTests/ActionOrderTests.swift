import Dispatch
import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp

/// A stand-in for sbd that logs each request's start and end as "op target", and keeps a held request unanswered
/// until the test releases it.
private final class HoldingSbd: Sendable {
  private let entries = OSAllocatedUnfairLock<[String]>(initialState: [])
  private let holds: [String: DispatchSemaphore]
  private let refused: Set<String>

  init(holding: [String], refusing: Set<String> = []) {
    holds = Dictionary(uniqueKeysWithValues: holding.map { ($0, DispatchSemaphore(value: 0)) })
    refused = refusing
  }

  func release(_ request: String) { holds[request]?.signal() }
  func releaseAll() { for hold in holds.values { hold.signal() } }

  var log: [String] { entries.withLock { $0 } }
  func started(_ request: String) -> Bool { log.contains("start \(request)") }
  func ended(_ request: String) -> Bool { log.contains("end \(request)") }

  /// A request's op and what it acts on, such as "stop a" or "rm-queue a,b".
  static func name(_ op: String, _ args: [String: JSON]) -> String {
    let ids = (args["sessions"] ?? args["targets"])?.strings?.joined(separator: ",")
    let target = args["session"]?.string ?? ids ?? args["group"]?.string
    return target.map { "\(op) \($0)" } ?? op
  }

  var send: @Sendable (String, [String: JSON]) throws -> JSON {
    { [self] op, args in
      let name = Self.name(op, args)
      entries.withLock { $0.append("start \(name)") }
      holds[name]?.wait()
      entries.withLock { $0.append("end \(name)") }
      if refused.contains(name) { throw Refusal(description: "refused") }
      return .null
    }
  }
}

/// A Resume can wait for a whole `git worktree add`. An action on another session doesn't wait for it.
@MainActor
@Suite struct ActionOrderDuringAResume {
  typealias Action = Named<@MainActor @Sendable (BoardModel) -> Void>

  /// Sessions a and b are in the project g, and c and d are in none. Session d is inside a's worktree.
  private func model(_ sbd: HoldingSbd) -> BoardModel {
    var d = groupedSession("d", group: nil)
    d.cwd = "/r/a/app"
    let model = appliedModel([
      groupedSession("a", group: "g"), groupedSession("b", group: "g"), groupedSession("c", group: nil), d,
    ])
    model.groups = [group("g", ["a", "b"])]
    model.send = sbd.send
    return model
  }

  /// Sends an action that nothing holds and waits for its answer. An earlier action that wrongly got through has
  /// started by then.
  private func letOthersThrough(_ model: BoardModel, _ sbd: HoldingSbd) async {
    model.setHighlighted("c", true)
    await settle { sbd.ended("highlight c") }
    #expect(sbd.ended("highlight c"))
    await SwitchboardAppTests.pause()
  }

  /// Sends `first`, which sbd holds, and then `second`, and checks that `second` starts only after `first` ended.
  private func expectInOrder(_ first: Action, _ second: Action) async {
    let (one, two) = (first.testDescription, second.testDescription)
    let sbd = HoldingSbd(holding: [one])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    first.value(model)
    second.value(model)
    await settle { sbd.started(one) }
    await SwitchboardAppTests.pause()
    #expect(sbd.log == ["start \(one)"])

    sbd.release(one)
    await settle { sbd.ended(two) }
    #expect(sbd.log == ["start \(one)", "end \(one)", "start \(two)", "end \(two)"])
  }

  nonisolated static let resumeA = Action("resume a") { $0.resume("a") }

  nonisolated static let unrelated: [Action] = [
    Named("send b") { $0.send("b", "hello") },
    Named("stop b") { $0.stop("b") },
    Named("pause b") { $0.pause("b") },
    Named("ack b") { $0.acknowledge("b") },
    Named("repos") { $0.loadRepos() },
    Named("chat g") { $0.newChat("g") },
    Named("manager") { $0.openManager() },
  ]

  @Test(arguments: unrelated)
  func anActionThatDoesNotTouchTheSessionIsSentWhileItResumes(_ action: Action) async {
    let sbd = HoldingSbd(holding: ["resume a"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    action.value(model)
    await settle { sbd.ended(action.testDescription) }

    #expect(sbd.ended(action.testDescription))
    #expect(!sbd.ended("resume a"))
  }

  @Test func twoSessionsResumeAtTheSameTime() async {
    let sbd = HoldingSbd(holding: ["resume a", "resume b"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    model.resume("b")
    await settle { sbd.started("resume a") && sbd.started("resume b") }

    #expect(sbd.started("resume a") && sbd.started("resume b"))
  }

  nonisolated static let earlier: [Action] = [
    Named("stop a") { $0.stop("a") },
    Named("pause a") { $0.pause("a") },
    Named("pause g") { $0.pauseGroup("g") },
    Named("resume d") { $0.resume("d") },
  ]

  @Test(arguments: earlier)
  func aResumeWaitsForAnEarlierActionOnItsSession(_ action: Action) async {
    await expectInOrder(action, Self.resumeA)
  }

  /// The actions on a or in its worktree, and the actions that can reach another session than they name.
  nonisolated static let later: [Action] = [
    Named("stop a") { $0.stop("a") },
    Named("pause a") { $0.pause("a") },
    Named("send a") { $0.send("a", "hello") },
    Named("resume d") { $0.resume("d") },
    Named("send d") { $0.send("d", "hello") },
    Named("pause g") { $0.pauseGroup("g") },
    Named("resume g") { $0.resumeGroup("g") },
    Named("group-account g") { $0.setGroupAccount("g", "/tmp/other") },
    Named("group-move b") { $0.moveToGroup(["b"], nil) },
    Named("group-rm g") { $0.deleteGroup("g") },
    Named("rm-queue b") { $0.queueRemovals(["b"], scope: .work) },
    Named("account-move b") { $0.perform("account-move", ["sessions": ["b"], "account": "/tmp/other"]) },
    Named("account-use") { $0.perform("account-use", ["account": "/tmp/other"]) },
    Named("new") { $0.create(NewSession(path: "/r/a", branch: "topic")) },
    Named("group-suggest") { $0.perform("group-suggest", ["accept": "s1"]) },
    Named("followup-start f") { $0.startFollowup("f") },
    Named("done b") { $0.setDone("b", true) },
    Named("run-schedule") { $0.perform("run-schedule", ["schedule": "r1"]) },
    Named("an-op-of-a-later-version b") { $0.perform("an-op-of-a-later-version", ["session": "b"]) },
  ]

  @Test(arguments: later)
  func anActionOnTheResumingSessionWaitsForTheResume(_ action: Action) async {
    await expectInOrder(Self.resumeA, action)
  }

  @Test func actionsThatWaitForAResumeKeepTheirOrder() async {
    let sbd = HoldingSbd(holding: ["resume a", "stop a"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    model.stop("a")
    model.send("a", "hello")
    sbd.release("resume a")
    await settle { sbd.started("stop a") }
    await letOthersThrough(model, sbd)
    #expect(sbd.started("stop a") && !sbd.started("send a"))

    sbd.release("stop a")
    await settle { sbd.ended("send a") }
    #expect(sbd.ended("send a"))
  }

  /// An action that can reach any session also holds the actions after it. A pause of g reads g's sessions when sbd
  /// runs it, and a session that starts after a switch of accounts uses the new account.
  @Test(arguments: [
    Action("pause g") { $0.pauseGroup("g") },
    Action("account-use") { $0.perform("account-use", ["account": "/tmp/other"]) },
  ])
  func anActionThatWaitsForAResumeHoldsTheActionsAfterIt(_ action: Action) async {
    let held = action.testDescription
    let sbd = HoldingSbd(holding: ["resume a", held])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    action.value(model)
    model.send("b", "hello")
    model.create(NewSession(path: "/r/b"))
    await settle { sbd.started("resume a") }
    await SwitchboardAppTests.pause()
    #expect(sbd.log == ["start resume a"])

    sbd.release("resume a")
    await settle { sbd.started(held) }
    await SwitchboardAppTests.pause()
    #expect(sbd.log.last == "start \(held)")

    sbd.release(held)
    await settle { sbd.ended("new") }
    #expect(sbd.log.suffix(5) == ["end \(held)", "start send b", "end send b", "start new", "end new"])
  }

  /// A Manager conversation has no worktree. Open Manager could otherwise start it before its Resume does.
  @Test func aResumeThatRecreatesNoWorktreeKeepsItsTurn() async {
    let sbd = HoldingSbd(holding: ["resume m"])
    defer { sbd.releaseAll() }
    let model = appliedModel([needsItem("m", manager: true), groupedSession("b", group: nil)])
    model.send = sbd.send

    model.resume("m")
    model.openManager()
    await settle { sbd.started("resume m") }
    await SwitchboardAppTests.pause()
    #expect(sbd.log == ["start resume m"])

    sbd.release("resume m")
    await settle { sbd.ended("manager") }
    #expect(sbd.log == ["start resume m", "end resume m", "start manager", "end manager"])
  }

  /// An action that waits for a Resume also waits for the actions that were on the queue before it.
  @Test func anActionThatWaitsForAResumeAlsoWaitsForEarlierActionsOnItsOtherSessions() async {
    let sbd = HoldingSbd(holding: ["resume a", "stop b"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    await settle { sbd.started("resume a") }
    model.stop("b")
    model.pauseGroup("g")
    sbd.release("resume a")
    await settle { sbd.ended("resume a") && sbd.started("stop b") }
    await SwitchboardAppTests.pause()
    #expect(sbd.started("stop b") && !sbd.started("pause g"))

    sbd.release("stop b")
    await settle { sbd.ended("pause g") }
    #expect(sbd.ended("pause g"))
  }

  @Test func aRefusedResumeLetsTheNextActionRun() async {
    let sbd = HoldingSbd(holding: ["resume a"], refusing: ["resume a"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    model.stop("a")
    sbd.release("resume a")
    await settle { sbd.ended("stop a") }

    #expect(sbd.ended("stop a"))
  }
}

/// What the app takes a request to act on.
@Suite struct ActionReach {
  private func work(_ id: String, host: String? = nil, repo: String? = "/r/main") -> SessionSummary {
    var s = groupedSession(id, group: nil)
    (s.host, s.repo) = (host, repo)
    return s
  }

  private func reach(_ op: String, _ args: [String: JSON], _ session: SessionSummary) -> ActionOrder.Reach {
    ActionOrder.Reach(op, args.merging(["session": .string(session.id)]) { $1 }, sessions: [session])
  }

  @Test func onlyAResumeOfAWorktreeOnThisMacRecreatesIt() {
    let local = work("a")
    #expect(
      reach("resume", [:], local) == .only(ActionOrder.Target(session: "a", folder: local.cwd, recreates: true)))
    #expect(reach("send", [:], local) == .only(ActionOrder.Target(session: "a", folder: local.cwd)))
    #expect(reach("resume", [:], work("a", host: "box")) == .only(ActionOrder.Target(session: "a", folder: nil)))
    let plain = work("a", repo: nil)
    #expect(reach("resume", [:], plain) == .only(ActionOrder.Target(session: "a", folder: plain.cwd)))
    var chat = work("a")
    chat.kind = .chat
    #expect(reach("resume", [:], chat) == .only(ActionOrder.Target(session: "a", folder: chat.cwd)))
  }

  /// A session that the app doesn't list has no folder to compare.
  @Test func anUnlistedSessionCanBeAnywhere() {
    #expect(ActionOrder.Reach("send", ["session": "gone"], sessions: [work("a")]) == .any)
  }

  @Test(arguments: [Card.Kind.permission, .question, .send, .script, .mcp, .trust, .account, .projectServers])
  func onlyAPromptsAnswerStaysInItsSession(_ kind: Card.Kind) throws {
    var s = work("a")
    var card = try cardFixture(7, session: "a", kind: .permission)
    card.kind = kind
    s.cards = [card]
    let stays = [.permission, .question].contains(kind)
    for behavior in ["allow", "deny"] {
      #expect((reach("answer", ["card": 7, "behavior": .string(behavior)], s) != .any) == stays)
    }
    #expect(reach("answer", ["card": 8], s) == .any)
  }

  @Test(arguments: TriageAction.allCases.filter { !$0.isSlow })
  func aChoiceOnTheItemsOwnSessionStaysInIt(_ action: TriageAction) {
    let leaves: [TriageAction] = [.done, .allow, .deny, .allowAutoMode]
    #expect((reach("choose", ["action": .string(action.rawValue)], work("a")) != .any) == !leaves.contains(action))
  }

  /// The item shows on the session, and sbd sends the answer to the operator.
  @Test func anAnswerToTheOperatorsQuestionLeavesTheSession() {
    var s = needsItem("a")
    #expect(reach("ack", [:], s) != .any)
    #expect(reach("choose", ["action": "reply"], s) != .any)
    s.triage?.source = .report
    #expect(reach("ack", [:], s) == .any)
    #expect(reach("choose", ["action": "reply"], s) == .any)
    #expect(reach("choose", ["options": ["1", "2"]], s) == .any)
    #expect(reach("send", [:], s) != .any)
  }

  @Test func aReplyWithSeveralPicksStaysInItsSession() {
    #expect(reach("choose", ["options": ["1", "2"]], work("a")) != .any)
    #expect(reach("choose", ["action": "later-version"], work("a")) == .any)
  }

  /// The folders as sbd compares them, with symlinks and with folders that are gone.
  @Test func aFolderIsInsideAWorktreeByEveryPathToIt() throws {
    let files = FileManager.default
    let top = files.temporaryDirectory.appendingPathComponent("order-\(UUID().uuidString)").path
    defer { try? files.removeItem(atPath: top) }
    try files.createDirectory(atPath: "\(top)/real/there", withIntermediateDirectories: true)
    try files.createSymbolicLink(atPath: "\(top)/alias", withDestinationPath: "\(top)/real")
    try files.createSymbolicLink(atPath: "\(top)/real/there/out", withDestinationPath: "\(top)/real")
    try files.createSymbolicLink(atPath: "\(top)/direct", withDestinationPath: "\(top)/real/gone")

    for inside in ["real/gone", "real/gone/app", "real/GONE", "alias/gone", "alias/gone/app", "direct", "direct/app"] {
      #expect(ActionOrder.isInside("\(top)/\(inside)", "\(top)/real/gone"), "\(inside)")
    }
    for outside in ["real", "real/there", "real/gone-2", "alias/there", "else/gone"] {
      #expect(!ActionOrder.isInside("\(top)/\(outside)", "\(top)/real/gone"), "\(outside)")
    }
    #expect(ActionOrder.isInside("\(top)/alias/there/app", "\(top)/real/there"))
    // The worktree's branch can hold a symlink to a folder outside it.
    #expect(ActionOrder.isInside("\(top)/real/there/out", "\(top)/real/there"))
    #expect(!ActionOrder.isInside(nil, "\(top)/real/gone"))
  }
}
