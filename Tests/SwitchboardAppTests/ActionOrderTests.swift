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

  /// Sessions a and b are in the project g, and the others are in none. Session d is inside a's worktree. Session e
  /// has a worktree of a's repository, and the repository of f is a folder inside a's.
  private func model(_ sbd: HoldingSbd, reportOnD: Bool = false) -> BoardModel {
    var d = groupedSession("d", group: nil)
    d.cwd = "/r/a/app"
    if reportOnD { d.triage?.source = .report }
    var e = groupedSession("e", group: nil)
    e.repo = "/r/a"
    var f = groupedSession("f", group: nil)
    f.repo = "/r/a/vendor"
    let model = appliedModel([
      groupedSession("a", group: "g"), groupedSession("b", group: "g"), groupedSession("c", group: nil), d, e, f,
    ])
    model.groups = [group("g", ["a", "b"])]
    model.send = sbd.send
    return model
  }

  /// Sends a request that waits for no action and waits for its answer. Every earlier action took its turn on the
  /// queue by then, and one that wrongly got through has started. An earlier action that waits on the queue keeps
  /// the request from its answer.
  private func letOthersThrough(_ model: BoardModel, _ sbd: HoldingSbd) async {
    model.loadRepos()
    await settle { sbd.ended("repos") }
    #expect(sbd.ended("repos"))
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

  nonisolated static let earlier: [Action] = [
    Named("stop a") { $0.stop("a") },
    Named("pause a") { $0.pause("a") },
    Named("pause g") { $0.pauseGroup("g") },
    Named("resume d") { $0.resume("d") },
    Named("resume e") { $0.resume("e") },
    Named("resume f") { $0.resume("f") },
    Named("resume c") { $0.resume("c") },
  ]

  @Test(arguments: earlier)
  func aResumeWaitsForAnEarlierActionOnItsSession(_ action: Action) async {
    await expectInOrder(action, Self.resumeA)
  }

  /// The actions on a or in its worktree, each Resume that recreates a worktree, and the actions that can reach
  /// another session than they name. The app can't tell whether c's repository shares its branches with a's.
  nonisolated static let later: [Action] = [
    Named("stop a") { $0.stop("a") },
    Named("pause a") { $0.pause("a") },
    Named("send a") { $0.send("a", "hello") },
    Named("resume d") { $0.resume("d") },
    Named("send d") { $0.send("d", "hello") },
    Named("ack d") { $0.acknowledge("d") },
    Named("resume e") { $0.resume("e") },
    Named("resume f") { $0.resume("f") },
    Named("resume c") { $0.resume("c") },
    Named("group-describe g") { $0.perform("group-describe", ["group": "g", "text": "new"]) },
    Named("group-describe-approve g") { $0.perform("group-describe-approve", ["group": "g", "text": "new"]) },
    Named("chat g") { $0.newChat("g") },
    Named("manager") { $0.openManager() },
    Named("operator") { $0.perform("operator", [:]) },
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

  /// Each row follows a held Resume of a. Every action in it waits apart from the queue: d is inside a's worktree,
  /// an ack can act on the operator, and a Resume that recreates a worktree waits for every earlier one.
  nonisolated static let waiting: [[Action]] = [
    [Named("stop a") { $0.stop("a") }, Named("send a") { $0.send("a", "hello") }],
    [Named("send d") { $0.send("d", "hello") }, Named("send a") { $0.send("a", "hello") }],
    [
      Named("ack d") { $0.acknowledge("d") }, Named("send b") { $0.send("b", "hello") },
      Named("send c") { $0.send("c", "hello") },
    ],
    [Named("ack d") { $0.acknowledge("d") }, Named("stop b") { $0.stop("b") }],
    [Named("send d") { $0.send("d", "hello") }, Named("ack b") { $0.acknowledge("b") }],
    [Named("ack d") { $0.acknowledge("d") }, Named("resume c") { $0.resume("c") }],
    [Named("send d") { $0.send("d", "hello") }, Named("resume c") { $0.resume("c") }],
    [Named("resume c") { $0.resume("c") }, Named("resume b") { $0.resume("b") }],
  ]

  /// sbd holds each request. The next one starts only after the test releases the one before it.
  @Test(arguments: waiting)
  func actionsThatWaitApartFromTheQueueKeepTheirOrder(_ actions: [Action]) async {
    let names = ["resume a"] + actions.map(\.testDescription)
    let sbd = HoldingSbd(holding: names)
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    for action in actions { action.value(model) }
    await letOthersThrough(model, sbd)
    await settle { sbd.started("resume a") }
    var expected = ["start resume a"]
    #expect(sbd.log.filter { !$0.hasSuffix("repos") } == expected)

    for (held, next) in zip(names, names.dropFirst()) {
      sbd.release(held)
      await settle { sbd.started(next) }
      await SwitchboardAppTests.pause()
      expected += ["end \(held)", "start \(next)"]
      #expect(sbd.log.filter { !$0.hasSuffix("repos") } == expected)
    }
  }

  /// A message to a's session waits for a's Resume and not for c's, which waits for a's too.
  @Test func anActionWaitsOnlyForTheResumeThatItMeets() async {
    let sbd = HoldingSbd(holding: ["resume a", "resume c"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    model.resume("c")
    model.send("a", "hello")
    await letOthersThrough(model, sbd)
    #expect(!sbd.started("send a"))
    sbd.release("resume a")
    await settle { sbd.ended("send a") }

    #expect(sbd.ended("send a") && !sbd.ended("resume c"))
  }

  /// The second Resume waits for the first. A message to another session passes both.
  @Test func aMessagePassesTwoResumes() async {
    let sbd = HoldingSbd(holding: ["resume a", "resume e"])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    model.resume("a")
    model.resume("e")
    model.send("c", "hello")
    await letOthersThrough(model, sbd)
    await settle { sbd.started("resume a") }

    #expect(Set(sbd.log) == ["start resume a", "start send c", "end send c", "start repos", "end repos"])
  }

  /// sbd closes the operator's question when the session's item is one by the time the ack arrives, whatever item
  /// the app last read. So an ack that waits for a Resume holds a later request that can reach any session, and a
  /// later Resume of another worktree.
  @Test(arguments: [
    (false, Action("operator") { $0.perform("operator", [:]) }), (false, Action("resume c") { $0.resume("c") }),
    (true, Action("operator") { $0.perform("operator", [:]) }), (true, Action("resume c") { $0.resume("c") }),
  ])
  func anActionAfterAnAckThatWaitsForAResumeWaitsForTheAck(reportOnD: Bool, action: Action) async {
    let name = action.testDescription
    let sbd = HoldingSbd(holding: ["resume a", "ack d"])
    defer { sbd.releaseAll() }
    let model = model(sbd, reportOnD: reportOnD)

    model.resume("a")
    model.acknowledge("d")
    // An ack of the operator's question waits on the queue, so no later request gets through.
    if !reportOnD { await letOthersThrough(model, sbd) }
    action.value(model)
    await settle { sbd.started("resume a") }
    await SwitchboardAppTests.pause()
    #expect(sbd.log.filter { !$0.hasSuffix("repos") } == ["start resume a"])

    sbd.release("resume a")
    await settle { sbd.started("ack d") }
    await SwitchboardAppTests.pause()
    #expect(sbd.started("ack d") && !sbd.started(name))

    sbd.release("ack d")
    await settle { sbd.ended(name) }
    #expect(
      sbd.log.filter { !$0.hasSuffix("repos") }
        == ["start resume a", "end resume a", "start ack d", "end ack d", "start \(name)", "end \(name)"])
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
    #expect(reach("resume", [:], local) == .only(ActionOrder.Target(session: "a", folder: local.cwd, recreates: true)))
    #expect(reach("send", [:], local) == .only(ActionOrder.Target(session: "a", folder: local.cwd)))
    #expect(reach("resume", [:], work("a", host: "box")) == .only(ActionOrder.Target(session: "a", folder: nil)))
    let plain = work("a", repo: nil)
    #expect(reach("resume", [:], plain) == .only(ActionOrder.Target(session: "a", folder: plain.cwd)))
    var chat = work("a")
    chat.kind = .chat
    #expect(reach("resume", [:], chat) == .only(ActionOrder.Target(session: "a", folder: chat.cwd)))
  }

  /// The request names no item, so the app can't tell whether sbd acts on the session or on the operator.
  @Test func onlyAnAckCanRunOnTheOperatorInPlaceOfItsSession() {
    let local = work("a")
    #expect(reach("ack", [:], local) == .only(ActionOrder.Target(session: "a", folder: local.cwd, orOperator: true)))
    #expect(reach("ack", ["undo": true], local) == reach("ack", [:], local))
  }

  /// Only `repos` acts on no session. sbd picks the conversation that the others open, and a project's description
  /// is in the prompt of each of its sessions.
  @Test(arguments: ["chat", "manager", "operator", "group-describe", "group-describe-approve", "later-version"])
  func aRequestThatNamesNoSessionCanReachAny(_ op: String) {
    #expect(ActionOrder.Reach(op, ["group": "g"], sessions: [work("a")]) == .any)
    #expect(ActionOrder.Reach("repos", [:], sessions: [work("a")]) == .noSession)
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
  @Test(arguments: [
    ("real/gone", true), ("real/gone/app", true), ("real/GONE", true), ("alias/gone", true), ("alias/gone/app", true),
    ("direct", true), ("direct/app", true), ("real/./gone", true), ("real/gone/./app", true),
    ("real", false), ("real/there", false), ("real/gone-2", false), ("alias/there", false), ("else/gone", false),
  ])
  func aFolderIsInsideAGoneWorktreeByEveryPathToIt(path: String, inside: Bool) throws {
    try inFolders { top in
      #expect(ActionOrder.isInside("\(top)/\(path)", "\(top)/real/gone") == inside)
      #expect(isFolderPath("\(top)/\(path)", atOrInside: "\(top)/real/gone") == inside)
    }
  }

  /// The worktree's parent is gone too, so sbd reads each name below it as text. It skips a `.` there and compares
  /// the names in any letter case.
  @Test(
    arguments: [
      ("none/./wt/a", "none/wt/a", true), ("none/wt/a", "none/./wt/a", true), ("none/wt/./a/app", "none/wt/a", true),
      ("none/WT/a", "none/wt/a", true), ("none/Stra\u{df}e", "none/STRASSE", nil), ("none/wt/b", "none/wt/a", false),
      ("none/wt", "none/wt/a", false),
    ] as [(String, String, Bool?)])
  func aFolderBelowAGoneParentMatchesAsSbdMatchesIt(path: String, root: String, inside: Bool?) throws {
    try inFolders { top in
      let sbd = isFolderPath("\(top)/\(path)", atOrInside: "\(top)/\(root)")
      #expect(ActionOrder.isInside("\(top)/\(path)", "\(top)/\(root)") == sbd)
      if let inside { #expect(sbd == inside) }
    }
  }

  @Test func aFolderThatExistsIsInsideByEveryPathToIt() throws {
    try inFolders { top in
      #expect(ActionOrder.isInside("\(top)/alias/there/app", "\(top)/real/there"))
      // The worktree's branch can hold a symlink to a folder outside it.
      #expect(ActionOrder.isInside("\(top)/real/there/out", "\(top)/real/there"))
      #expect(!ActionOrder.isInside("\(top)/real/there", "\(top)/real/there/app"))
      #expect(!ActionOrder.isInside(nil, "\(top)/real/gone"))
      #expect(!ActionOrder.isInside("\(top)/real/gone", nil))
    }
  }

  /// The app may not read `locked`, so it can't see that `locked/link` leads into the worktree. sbd can have access
  /// that the app lacks. Root may read every folder, so the test needs another user.
  @Test(.enabled(if: getuid() != 0), arguments: ["locked/link", "locked/link/app", "locked/gone"])
  func aFolderBehindOneThatTheAppCannotReadCountsAsInside(path: String) throws {
    try inFolders { top in
      let files = FileManager.default
      try files.createDirectory(atPath: "\(top)/locked", withIntermediateDirectories: true)
      try files.createSymbolicLink(atPath: "\(top)/locked/link", withDestinationPath: "\(top)/real/gone")
      try files.setAttributes([.posixPermissions: 0], ofItemAtPath: "\(top)/locked")
      defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(top)/locked") }

      #expect(ActionOrder.isInside("\(top)/\(path)", "\(top)/real/gone"))
      #expect(ActionOrder.isInside("\(top)/real/gone", "\(top)/\(path)"))
    }
  }

  /// A path that is empty or not absolute names no place on the disk.
  @Test(arguments: ["", "relative/gone"])
  func aFolderThatTheAppCannotPlaceCountsAsInside(path: String) throws {
    try inFolders { top in
      #expect(ActionOrder.isInside(path, "\(top)/real/gone"))
      #expect(ActionOrder.isInside("\(top)/real/gone", path))
      #expect(!ActionOrder.isInside("\(top)/real/there", "\(top)/real/gone"))
    }
  }

  /// Runs `body` with a folder that holds `real/there`, the symlink `alias` to `real`, the symlink `real/there/out`
  /// to `real`, and the symlink `direct` to `real/gone`, which doesn't exist.
  private func inFolders(_ body: (String) throws -> Void) throws {
    let files = FileManager.default
    let top = files.temporaryDirectory.appendingPathComponent("order-\(UUID().uuidString)").path
    defer { try? files.removeItem(atPath: top) }
    try files.createDirectory(atPath: "\(top)/real/there", withIntermediateDirectories: true)
    try files.createSymbolicLink(atPath: "\(top)/alias", withDestinationPath: "\(top)/real")
    try files.createSymbolicLink(atPath: "\(top)/real/there/out", withDestinationPath: "\(top)/real")
    try files.createSymbolicLink(atPath: "\(top)/direct", withDestinationPath: "\(top)/real/gone")
    try body(top)
  }
}
