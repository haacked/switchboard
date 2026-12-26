import Dispatch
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

/// A Resume can wait for a whole `git worktree add`. Only the actions on its own session wait for it.
@MainActor
@Suite struct ActionOrderDuringAResume {
  typealias Action = Named<@MainActor @Sendable (BoardModel) -> Void>

  /// Sessions a and b are in the project g, and c and d are in none. Session d shares a's worktree.
  private func model(_ sbd: HoldingSbd) -> BoardModel {
    var d = groupedSession("d", group: nil)
    d.cwd = "/r/a"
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
    model.rename("c", to: "probe")
    await settle { sbd.ended("rename c") }
    #expect(sbd.ended("rename c"))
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
    Named("repos") { $0.loadRepos() },
    // It opens the chat of a's project and doesn't touch a.
    Named("chat g") { $0.newChat("g") },
    Named("group-rm g") { $0.deleteGroup("g") },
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
  ]

  @Test(arguments: earlier)
  func aResumeWaitsForAnEarlierActionOnItsSession(_ action: Action) async {
    await expectInOrder(action, Self.resumeA)
  }

  nonisolated static let later: [Action] = [
    Named("stop a") { $0.stop("a") },
    Named("pause a") { $0.pause("a") },
    Named("send a") { $0.send("a", "hello") },
    Named("pause g") { $0.pauseGroup("g") },
    Named("resume g") { $0.resumeGroup("g") },
    Named("group-account g") { $0.setGroupAccount("g", "/tmp/other") },
    Named("group-move b,a") { $0.moveToGroup(["b", "a"], nil) },
    Named("rm-queue a") { $0.queueRemovals(["a"], scope: .work) },
    Named("account-move a") { $0.perform("account-move", ["sessions": ["a"], "account": "/tmp/other"]) },
    Named("account-move") { $0.perform("account-move", ["account": "/tmp/other"]) },
    Named("resume d") { $0.resume("d") },
    Named("send d") { $0.send("d", "hello") },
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

  /// The project's pause waits for a's Resume, so a later message to b waits for the pause.
  @Test func anActionWaitsForAnEarlierOneThatWaitsForAResume() async {
    let sbd = HoldingSbd(holding: ["resume a", "pause g"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    model.pauseGroup("g")
    model.send("b", "hello")
    await letOthersThrough(model, sbd)
    #expect(!sbd.started("pause g") && !sbd.started("send b"))

    sbd.release("resume a")
    await settle { sbd.started("pause g") }
    await SwitchboardAppTests.pause()
    #expect(sbd.started("pause g") && !sbd.started("send b"))

    sbd.release("pause g")
    await settle { sbd.ended("send b") }
    #expect(sbd.ended("send b"))
  }

  /// sbd reads the project's account when it makes a session, so the new session waits for the change.
  @Test func aNewSessionWaitsForAnEarlierChangeOfItsProject() async {
    let sbd = HoldingSbd(holding: ["resume a", "group-account g"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    model.setGroupAccount("g", "/tmp/other")
    model.create(NewSession(path: "/tmp/repo", group: "g"))
    sbd.release("resume a")
    await settle { sbd.started("group-account g") }
    await letOthersThrough(model, sbd)
    #expect(sbd.started("group-account g") && !sbd.started("new g"))

    sbd.release("group-account g")
    await settle { sbd.ended("new g") }
    #expect(sbd.ended("new g"))
  }

  /// Until sbd moves a out of g, a pause of g would also pause a.
  @Test func aProjectsPauseWaitsForAnEarlierMoveOutOfIt() async {
    let sbd = HoldingSbd(holding: ["resume a", "group-move a"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    #expect(model.moveToGroup(["a"], nil))
    model.pauseGroup("g")
    await letOthersThrough(model, sbd)
    #expect(!sbd.started("group-move a") && !sbd.started("pause g"))

    sbd.release("resume a")
    await settle { sbd.started("group-move a") }
    await SwitchboardAppTests.pause()
    #expect(sbd.started("group-move a") && !sbd.started("pause g"))

    sbd.release("group-move a")
    await settle { sbd.ended("pause g") }
    #expect(sbd.ended("pause g"))
  }

  nonisolated static let onProjectG: [Action] = [
    Named("group-move b") { $0.moveToGroup(["b"], nil) },
    Named("group-rm g") { $0.deleteGroup("g") },
  ]

  @Test(arguments: onProjectG)
  func aWaitingMoveDoesNotHoldOtherActionsOnTheProjectItLeaves(_ action: Action) async {
    let sbd = HoldingSbd(holding: ["resume a"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    #expect(model.moveToGroup(["a"], nil))
    action.value(model)
    await settle { sbd.ended(action.testDescription) }

    #expect(sbd.ended(action.testDescription))
    #expect(!sbd.started("group-move a"))
  }

  /// A card of session c that sends a message to session a.
  private func sendCard() throws -> Card {
    let json: JSON = [
      "id": 7, "session": "c", "kind": "send", "tool": "send_group", "summary": "", "input": [:], "questions": [],
      "since": 0, "deferred": false, "hookClosed": false,
      "send": [
        "group": "g", "groupName": "g", "text": "Rebase.", "targets": [["id": "a", "name": "a"]], "expires": 0,
      ],
    ]
    return try JSONCoding.convert(json, to: Card.self)
  }

  @Test func aProjectMessageWaitsForTheResumeOfARecipient() async throws {
    let card = try sendCard()
    await expectInOrder(Self.resumeA, Named("answer c") { $0.answer(card, behavior: "allow") })
  }

  @Test func aDeniedProjectMessageDoesNotWaitForAResume() async throws {
    let card = try sendCard()
    let sbd = HoldingSbd(holding: ["resume a"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    model.answer(card, behavior: "deny")
    await settle { sbd.ended("answer c") }

    #expect(sbd.ended("answer c"))
    #expect(!sbd.ended("resume a"))
  }

  /// A Resume counts the sessions at or below its worktree's folder on this Mac, and only when sbd made the worktree.
  @Test func aResumeCountsTheSessionsInItsWorktree() {
    func session(_ id: String, _ cwd: String, repo: String? = "/r/main", host: String? = nil) -> SessionSummary {
      var s = groupedSession(id, group: nil)
      (s.cwd, s.repo, s.host) = (cwd, repo, host)
      return s
    }
    let sessions = [
      session("a", "/w/fix"), session("same", "/w/fix"), session("below", "/w/fix/app", repo: nil),
      session("prefix", "/w/fix-2"), session("remote", "/w/fix", host: "box"), session("above", "/w", repo: nil),
      session("none", ""),
    ]
    func targets(_ id: String) -> Set<String> {
      ActionOrder.targets("resume", ["session": .string(id)], sessions: sessions)
    }

    #expect(targets("a") == ["a", "same", "below"])
    for id in ["below", "prefix", "remote", "above", "none"] { #expect(targets(id) == [id]) }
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
