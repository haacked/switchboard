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

/// A slow action can wait for git to make or remove a whole worktree. An action on another session doesn't wait for it.
@MainActor
@Suite struct ActionOrderDuringASlowAction {
  typealias Action = Named<@MainActor @Sendable (BoardModel) -> Void>

  /// Sessions a and b are in the project g, and the others are in none. Session d is inside a's worktree. Session e
  /// has a worktree of a's repository, and the repository of f is a folder inside a's. Only b's folder exists. The
  /// docket row k and the follow-ups u and v have no folder. As in sbd's answers, the follow-ups are apart from the
  /// other sessions.
  private func model(_ sbd: HoldingSbd, reportOnA: Bool = false, adding more: [SessionSummary] = []) -> BoardModel {
    var b = groupedSession("b", group: "g")
    b.cwd = NSTemporaryDirectory()
    var d = groupedSession("d", group: nil)
    d.cwd = "/r/a/app"
    var e = groupedSession("e", group: nil)
    e.repo = "/r/a"
    var f = groupedSession("f", group: nil)
    f.repo = "/r/a/vendor"
    var a = groupedSession("a", group: "g")
    if reportOnA { a.triage?.source = .report }
    let model = appliedModel(
      [a, b, groupedSession("c", group: nil), d, e, f, docketSession("k")] + more,
      followups: [unstartedFollowup("u"), unstartedFollowup("v")])
    model.groups = [group("g", ["a", "b"])]
    model.send = sbd.send
    return model
  }

  /// Sends `probe`, a request that waits for no action, and waits for its answer. Every earlier action took its turn
  /// on the queue by then, and one that wrongly got through has started. An earlier action that waits on the queue
  /// keeps the request from its answer. `repos` can't be the probe while a session starts.
  private func letOthersThrough(_ model: BoardModel, _ sbd: HoldingSbd, probe: Action = Self.repos) async {
    probe.value(model)
    await settle { sbd.ended(probe.testDescription) }
    #expect(sbd.ended(probe.testDescription))
    await SwitchboardAppTests.pause()
  }

  /// Sends `first`, which sbd holds, and then `second`, and checks that `second` starts only after `first` ended.
  private func expectInOrder(_ first: Action, _ second: Action, adding more: [SessionSummary] = []) async {
    let (one, two) = (first.testDescription, second.testDescription)
    let sbd = HoldingSbd(holding: [one])
    defer { sbd.releaseAll() }
    let model = model(sbd, adding: more)

    first.value(model)
    second.value(model)
    await settle { sbd.started(one) }
    await SwitchboardAppTests.pause()
    #expect(sbd.log == ["start \(one)"])

    sbd.release(one)
    await settle { sbd.ended(two) }
    #expect(sbd.log == ["start \(one)", "end \(one)", "start \(two)", "end \(two)"])
  }

  /// Sends `first`, which sbd holds, and then `second`, and checks that sbd answers `second` in the meantime.
  private func expectToPass(_ first: Action, _ second: Action, adding more: [SessionSummary] = []) async {
    let (one, two) = (first.testDescription, second.testDescription)
    let sbd = HoldingSbd(holding: [one])
    defer { sbd.releaseAll() }
    let model = model(sbd, adding: more)

    first.value(model)
    second.value(model)
    await settle { sbd.started(one) && sbd.ended(two) }

    #expect(sbd.started(one) && sbd.ended(two) && !sbd.ended(one))
  }

  /// Sends the actions, each of which sbd holds. The next one starts only after the test releases the one before it.
  private func expectEachInTurn(_ actions: [Action], probe: Action = Self.repos) async {
    let names = actions.map(\.testDescription)
    let sbd = HoldingSbd(holding: names)
    defer { sbd.releaseAll() }
    let model = model(sbd)
    var log: [String] { sbd.log.filter { !$0.hasSuffix(" \(probe.testDescription)") } }

    for action in actions { action.value(model) }
    await letOthersThrough(model, sbd, probe: probe)
    await settle { sbd.started(names[0]) }
    var expected = ["start \(names[0])"]
    #expect(log == expected)

    for (held, next) in zip(names, names.dropFirst()) {
      sbd.release(held)
      await settle { sbd.started(next) }
      await SwitchboardAppTests.pause()
      expected += ["end \(held)", "start \(next)"]
      #expect(log == expected)
    }
  }

  nonisolated static func cleanup(_ id: String) -> Action {
    Named("cleanup \(id)") { model in
      if let session = model.summary(id) { model.cleanup(session) }
    }
  }

  nonisolated static func send(_ id: String) -> Action { Named("send \(id)") { $0.send(id, "hello") } }
  nonisolated static func stop(_ id: String) -> Action { Named("stop \(id)") { $0.stop(id) } }
  nonisolated static func restore(_ id: String) -> Action {
    Named("restore \(id)") { $0.restore(id, skipCommand: false) }
  }
  nonisolated static func note(_ id: String) -> Action {
    Named("note \(id)") { $0.addNote(id, text: "later", todo: false) }
  }

  /// Allows the first card of the session.
  nonisolated static func allow(_ id: String) -> Action {
    Named("answer \(id)") { model in
      if let card = model.summary(id)?.cards.first { model.answer(card, behavior: "allow") }
    }
  }

  /// The start makes a worktree, which can take git minutes. The session that asked is on the host and has no part in
  /// it.
  @Test(arguments: [send("b"), stop("b"), note("k"), send("m"), note("m")])
  func anActionPassesTheAllowOfALocalStartCard(_ action: Action) async throws {
    await expectToPass(Self.allow("m"), action, adding: [try localStartCaller("m")])
  }

  /// An allow and a start from the app can ask one repository for the same branch.
  @Test func aNewSessionWaitsForTheAllowOfALocalStartCard() async throws {
    await expectInOrder(Self.allow("m"), Self.new, adding: [try localStartCaller("m")])
  }

  nonisolated static let repos = Action("repos") { $0.loadRepos() }
  nonisolated static let resumeA = Action("resume a") { $0.resume("a") }
  nonisolated static let removeA = Action("rm a") { $0.delete("a") }
  nonisolated static let startU = Action("followup-start u") { $0.startFollowup("u") }
  nonisolated static let new = Action("new") { $0.create(NewSession(path: "/r/a", branch: "topic")) }

  /// The slow actions that make or remove a's folder.
  nonisolated static let onA = [resumeA, removeA, cleanup("a")]
  /// The slow actions that start a session in a folder that sbd picks.
  nonisolated static let starts = [startU, new]

  nonisolated static let unrelated: [Action] = [
    send("b"),
    stop("b"),
    Named("pause b") { $0.pause("b") },
    Named("ack b") { $0.acknowledge("b") },
    restore("b"),
  ]

  @Test(.serialized, arguments: onA + starts, unrelated)
  func anActionOnAnUnrelatedSessionPassesASlowAction(_ slow: Action, _ action: Action) async {
    await expectToPass(slow, action)
  }

  /// None of these acts in a's folder. An empty folder is not a's, and c's folder is gone but is not a's either.
  @Test(.serialized, arguments: onA, [repos, send("c"), note("u"), note("k")])
  func anActionOutsideTheFolderPassesTheSlowActionThatChangesIt(_ slow: Action, _ action: Action) async {
    await expectToPass(slow, action)
  }

  /// An ack uses no folder and no host. One that waited would hold every action after it.
  @Test(arguments: [
    (resumeA, "d"), (removeA, "d"), (cleanup("a"), "d"), (startU, "c"), (new, "c"),
    (removeM, "n"), (cleanup("m"), "n"), (newOnMini, "n"),
  ])
  func anAckOnAnotherSessionPassesASlowAction(_ slow: Action, _ id: String) async {
    await expectToPass(slow, Named("ack \(id)") { $0.acknowledge(id) }, adding: Self.onHosts)
  }

  nonisolated static let otherSlow: [Action] = [
    Named("resume c") { $0.resume("c") }, Named("rm c") { $0.delete("c") }, cleanup("c"),
    Named("followup-start v") { $0.startFollowup("v") },
    Named("new g") { $0.create(NewSession(path: "/r/e", branch: "other", group: "g")) },
  ]

  @Test(arguments: zip(onA + starts, otherSlow))
  func slowActionsRunOneAtATime(_ first: Action, _ second: Action) async {
    await expectInOrder(first, second)
  }

  nonisolated static let anySession: [Action] = [
    Named("operator") { $0.perform("operator", [:]) }, Named("rm b") { $0.remove("b") },
    Named("reclaim b") { $0.reclaim("b") },
  ]

  /// A removal that keeps the worktree and a reclaim aren't slow, so they wait on the queue as any other action.
  @Test(.serialized, arguments: onA + starts, anySession)
  func anActionThatCanReachAnySessionWaitsForASlowAction(_ slow: Action, _ action: Action) async {
    await expectInOrder(slow, action)
  }

  nonisolated static let inTheFolder: [(Action, Action)] = [
    (removeA, stop("a")), (removeA, send("a")), (removeA, send("d")),
    (removeA, restore("a")),
    (removeA, restore("d")),
    (cleanup("a"), stop("a")), (cleanup("a"), send("a")), (cleanup("a"), send("d")),
    (cleanup("a"), restore("a")),
    (resumeA, restore("a")), (startU, note("u")),
  ]

  @Test(arguments: inTheFolder)
  func anActionOnTheSessionOrInItsFolderWaitsForTheSlowAction(_ slow: Action, _ action: Action) async {
    await expectInOrder(slow, action)
  }

  /// These aren't slow, so each keeps its turn on the queue and holds the actions after it.
  @Test(arguments: [
    restore("a"), Action("rm a") { $0.remove("a") },
    Action("reclaim a") { $0.reclaim("a") },
  ])
  func anActionThatIsNotSlowHoldsTheNextOne(_ action: Action) async {
    await expectInOrder(action, Self.send("b"))
  }

  // MARK: - Slow actions that start a session

  /// The new worktree can take the path of a folder that is gone. claude could otherwise start in a half-made checkout.
  @Test(.serialized, arguments: starts, ["real/gone", "real/gone/app", "alias/gone", "direct"])
  func anActionWhoseFolderIsGoneWaitsForAStart(_ start: Action, path: String) async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }

    await expectInOrder(start, Self.send("s"), adding: [session("s", in: "\(top)/\(path)")])
  }

  @Test(arguments: ["real/there", "alias/there", "real/there/out"])
  func anActionWhoseFolderExistsPassesAStart(path: String) async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }

    await expectToPass(Self.new, Self.send("s"), adding: [session("s", in: "\(top)/\(path)")])
  }

  /// The app can't see whether the folder is gone. Root may read every folder, so the test needs another user.
  @Test(.enabled(if: getuid() != 0), arguments: ["locked/link", "locked/gone"])
  func anActionWhoseFolderTheAppCannotReadWaitsForAStart(path: String) async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    try addLockedFolder(in: top)
    defer { unlockFolder(in: top) }

    await expectInOrder(Self.new, Self.send("s"), adding: [session("s", in: "\(top)/\(path)")])
  }

  /// git makes the folder early in the checkout, so a folder that exists by the click can be half made.
  @Test(arguments: starts)
  func anActionWaitsForAStartThatAlreadyMadeItsFolder(_ start: Action) async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    let sbd = HoldingSbd(holding: [start.testDescription])
    defer { sbd.releaseAll() }
    let model = model(sbd, adding: [session("s", in: "\(top)/real/gone")])

    start.value(model)
    await settle { sbd.started(start.testDescription) }
    try FileManager.default.createDirectory(atPath: "\(top)/real/gone", withIntermediateDirectories: false)
    model.send("s", "hello")
    await letOthersThrough(model, sbd, probe: Self.send("b"))
    #expect(!sbd.started("send s"))

    sbd.release(start.testDescription)
    await settle { sbd.ended("send s") }
    #expect(sbd.ended("send s"))
  }

  /// The folder still exists at the click. The removal before the start deletes it, and the start can make it again.
  @Test func anActionWaitsForAStartAfterTheRemovalOfItsFolder() async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    let sbd = HoldingSbd(holding: ["rm r", "new"])
    defer { sbd.releaseAll() }
    let folder = "\(top)/real/there"
    let model = model(sbd, adding: [session("r", in: folder), session("s", in: folder)])

    model.delete("r")
    Self.new.value(model)
    model.send("s", "hello")
    await letOthersThrough(model, sbd, probe: Self.send("b"))
    await settle { sbd.started("rm r") }
    #expect(!sbd.started("send s"))

    try FileManager.default.removeItem(atPath: folder)
    sbd.release("rm r")
    await settle { sbd.started("new") }
    await SwitchboardAppTests.pause()
    #expect(sbd.started("new") && !sbd.started("send s"))

    sbd.release("new")
    await settle { sbd.ended("send s") }
    #expect(sbd.ended("send s"))
  }

  /// When something outside the app removed the folder of s, for a start that waits for the removal of a's worktree.
  enum Removed: String, CaseIterable, Sendable {
    case never
    /// The message goes out before the start begins.
    case beforeTheMessage
    /// The start begins and makes the folder again before the message goes out.
    case beforeTheStartMadeItAgain
  }

  /// The app looks for the folder once, at the start's turn, and the folder exists then. sbd has to refuse a message
  /// that would start claude in a half-made checkout (#1221).
  @Test(.serialized, arguments: starts, Removed.allCases)
  func aStartLooksForMissingFoldersOnlyAtItsTurn(_ start: Action, removed: Removed) async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    let name = start.testDescription
    let sbd = HoldingSbd(holding: ["rm a", name])
    defer { sbd.releaseAll() }
    let folder = "\(top)/real/there"
    let model = model(sbd, adding: [session("s", in: folder)])

    model.delete("a")
    start.value(model)
    await letOthersThrough(model, sbd, probe: Self.stop("b"))
    if removed != .never { try FileManager.default.removeItem(atPath: folder) }
    if removed == .beforeTheStartMadeItAgain {
      sbd.release("rm a")
      await settle { sbd.started(name) }
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
    }
    model.send("s", "hello")
    await letOthersThrough(model, sbd, probe: Self.send("b"))
    #expect(sbd.ended("send s") && !sbd.ended(name))
  }

  /// The first start made the folder by the time of the message. It can fail and remove the folder, and the second
  /// start can then make it.
  @Test(.serialized, arguments: [false, true])
  func anActionWaitsForEachStartThatCanMakeItsFolder(secondStartFindsTheFolder: Bool) async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    let sbd = HoldingSbd(holding: ["rm a", "followup-start u", "new"])
    defer { sbd.releaseAll() }
    let folder = "\(top)/real/gone"
    let model = model(sbd, adding: [session("s", in: folder)])

    model.delete("a")
    Self.startU.value(model)
    if !secondStartFindsTheFolder { Self.new.value(model) }
    await letOthersThrough(model, sbd, probe: Self.stop("b"))
    sbd.release("rm a")
    await settle { sbd.started("followup-start u") }
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
    if secondStartFindsTheFolder { Self.new.value(model) }
    model.send("s", "hello")
    await letOthersThrough(model, sbd, probe: Self.send("b"))

    sbd.release("followup-start u")
    await settle { sbd.started("new") }
    await SwitchboardAppTests.pause()
    #expect(!sbd.started("send s"))
    sbd.release("new")
    await settle { sbd.ended("send s") }
    #expect(sbd.ended("send s"))
  }

  /// The first start made the folder and ended. A start on a host is still unfinished, and no local folder is its own.
  @Test func aStartOnAHostCarriesNoFolderToALaterStart() async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    let sbd = HoldingSbd(holding: ["followup-start u", "new", "followup-start v"])
    defer { sbd.releaseAll() }
    let folder = "\(top)/real/gone"
    let model = model(sbd, adding: Self.onHosts + [session("s", in: folder)])

    Self.startU.value(model)
    Self.newOnMini.value(model)
    // The start on the host has to take its turn before the first start ends.
    await letOthersThrough(model, sbd, probe: Self.stop("b"))
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
    sbd.release("followup-start u")
    await settle { sbd.started("new") }
    model.startFollowup("v")
    model.send("s", "hello")
    await settle { sbd.ended("send s") }

    #expect(sbd.ended("send s") && !sbd.ended("new"))
  }

  /// The app can't read the folder of t. The folder of s exists, so no start can make it. Root may read every
  /// folder, so the test needs another user.
  @Test(
    .serialized, .enabled(if: getuid() != 0),
    arguments: ["locked/link", "locked/gone"], [[new], [new, Action("followup-start v") { $0.startFollowup("v") }]])
  func anActionPassesAStartWhenOnlyAnotherSessionsFolderIsUnreadable(path: String, starts: [Action]) async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    try addLockedFolder(in: top)
    defer { unlockFolder(in: top) }
    let sbd = HoldingSbd(holding: starts.map(\.testDescription))
    defer { sbd.releaseAll() }
    let model = model(sbd, adding: [session("s", in: "\(top)/real/there"), session("t", in: "\(top)/\(path)")])

    for start in starts { start.value(model) }
    model.send("s", "hello")
    await settle { sbd.ended("send s") }

    #expect(sbd.ended("send s") && !sbd.ended("new"))
  }

  /// The app can't tell whether t's removal reaches the folder of s, so an action on s waits for the removal. It
  /// doesn't wait for the start that follows.
  @Test(.enabled(if: getuid() != 0))
  func anActionPassesAStartThatFollowsTheRemovalOfAnUnreadableFolder() async throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    try addLockedFolder(in: top)
    defer { unlockFolder(in: top) }
    let sbd = HoldingSbd(holding: ["rm t", "new"])
    defer { sbd.releaseAll() }
    let model = model(
      sbd, adding: [session("s", in: "\(top)/real/there"), session("t", in: "\(top)/locked/gone")])

    model.delete("t")
    Self.new.value(model)
    await letOthersThrough(model, sbd, probe: Action("ack b") { $0.acknowledge("b") })
    sbd.release("rm t")
    await settle { sbd.started("new") }
    model.send("s", "hello")
    await settle { sbd.ended("send s") }

    #expect(sbd.ended("send s") && !sbd.ended("new"))
  }

  /// A start changes the list of repositories. The read waits apart from the queue, so a message still goes out.
  @Test(arguments: starts)
  func theListOfRepositoriesWaitsForAStartApartFromTheQueue(_ start: Action) async {
    await expectEachInTurn([start, Self.repos], probe: Self.send("b"))
  }

  /// The list waits for a start that itself waits for another slow action.
  @Test func theListOfRepositoriesWaitsForAStartThatWaits() async {
    await expectEachInTurn([Self.removeA, Self.new, Self.repos], probe: Self.send("b"))
  }

  /// The first start holds the list. The second one changes the list, so it waits for the read.
  @Test func aStartWaitsForAnEarlierReadOfTheListOfRepositories() async {
    await expectEachInTurn([Self.new, Self.repos, Self.startU], probe: Self.send("b"))
  }

  /// The app keeps the answer that arrives last, so sbd gets a read only after it answered the one before it. The
  /// second read comes after the start ended, while the first one still runs apart from the queue.
  @Test func aReadOfTheListOfRepositoriesWaitsForAnEarlierRead() async {
    let sbd = HoldingSbd(holding: ["new", "repos"])
    defer { sbd.releaseAll() }
    let model = model(sbd)
    var reads: [String] { sbd.log.filter { $0.hasSuffix(" repos") } }

    Self.new.value(model)
    model.loadRepos()
    // The first read has to leave the queue before the start ends.
    await letOthersThrough(model, sbd, probe: Self.stop("b"))
    sbd.release("new")
    await settle { sbd.started("repos") }
    model.loadRepos()
    await letOthersThrough(model, sbd, probe: Self.send("b"))
    #expect(reads == ["start repos"])

    sbd.release("repos")
    await settle { reads.count == 3 }
    await SwitchboardAppTests.pause()
    #expect(reads == ["start repos", "end repos", "start repos"])
    sbd.release("repos")
    await settle { reads.count == 4 }
    #expect(reads == ["start repos", "end repos", "start repos", "end repos"])
  }

  // MARK: - Requests that the app sends apart from an action

  nonisolated static let accounts = [
    AccountInfo(name: "a", folder: "/a", active: true, sessions: 0),
    AccountInfo(name: "b", folder: "/b", active: false, sessions: 2),
  ]

  /// sbd lists no session that a cleanup or a start holds, and the app switches without asking when the list is
  /// empty. The switch itself waits for the slow action too.
  @Test(arguments: [cleanup("a"), new])
  func aSwitchOfAccountsReadsTheSessionsToMoveAfterASlowAction(_ slow: Action) async {
    let name = slow.testDescription
    let sbd = HoldingSbd(holding: [name])
    defer { sbd.releaseAll() }
    let model = model(sbd)
    model.accounts = Self.accounts

    slow.value(model)
    model.useAccount("/b")
    await settle { sbd.started(name) }
    await SwitchboardAppTests.pause()
    #expect(sbd.log == ["start \(name)"])

    sbd.release(name)
    await settle { sbd.ended("account-use") }
    #expect(
      sbd.log == [
        "start \(name)", "end \(name)", "start account-move", "end account-move", "start account-use",
        "end account-use",
      ])
  }

  /// The account menu reads the sessions to move when it opens. A read that waited would hold every later action.
  @Test(arguments: [cleanup("a"), new])
  func theAccountMenusReadPassesASlowAction(_ slow: Action) async {
    let name = slow.testDescription
    let sbd = HoldingSbd(holding: [name])
    defer { sbd.releaseAll() }
    let model = model(sbd)
    model.accounts = Self.accounts

    slow.value(model)
    model.readMovable()
    model.send("b", "hello")
    await settle { sbd.ended("account-move") && sbd.ended("send b") }

    #expect(sbd.ended("account-move") && sbd.ended("send b") && !sbd.ended(name))
  }

  // MARK: - Hosts

  /// A session in a folder that this Mac doesn't have.
  nonisolated private static func hosted(_ id: String, on host: String, box: String? = nil) -> SessionSummary {
    var s = groupedSession(id, group: nil)
    (s.host, s.box) = (host, box)
    return s
  }

  /// Sessions m and n share a host, o is on another one, and p has a devbox of its own on the host of m and n.
  nonisolated static let onHosts = [
    hosted("m", on: "mini"), hosted("n", on: "mini"), hosted("o", on: "maxi"), hosted("p", on: "mini", box: "box-p"),
  ]
  nonisolated static let removeM = Action("rm m") { $0.delete("m") }
  nonisolated static let newOnMini = Action("new") {
    $0.create(NewSession(path: "/r/a", branch: "topic", host: "mini"))
  }
  nonisolated static let newOnThisMac = Action("new") {
    $0.create(NewSession(path: "/r/a", branch: "topic", host: SessionHost.local))
  }

  /// The app can't compare folders on a host.
  @Test(arguments: [removeM, cleanup("m"), newOnMini])
  func anActionOnTheSameHostWaitsForTheSlowAction(_ slow: Action) async {
    await expectInOrder(slow, Self.send("n"), adding: Self.onHosts)
  }

  /// The folder of c is gone on this Mac, and a start on a host can't make it.
  @Test(.serialized, arguments: [removeM, cleanup("m"), newOnMini], [send("o"), send("p"), send("b"), send("c")])
  func anActionOnAnotherMachinePassesASlowActionOnAHost(_ slow: Action, _ action: Action) async {
    await expectToPass(slow, action, adding: Self.onHosts)
  }

  @Test(arguments: [removeA, startU, new, newOnThisMac, Action("rm p") { $0.delete("p") }])
  func anActionOnAHostPassesASlowActionOnAnotherMachine(_ slow: Action) async {
    await expectToPass(slow, Self.send("n"), adding: Self.onHosts)
  }

  @Test func aStartThatNamesThisMacHoldsAnActionWhoseFolderIsGone() async {
    await expectInOrder(Self.newOnThisMac, Self.send("c"))
  }

  // MARK: - The order around a Resume

  nonisolated static let earlier: [Action] = [
    stop("a"),
    Named("pause a") { $0.pause("a") },
    Named("pause g") { $0.pauseGroup("g") },
    Named("resume d") { $0.resume("d") },
    Named("resume e") { $0.resume("e") },
    Named("resume f") { $0.resume("f") },
    Named("resume c") { $0.resume("c") },
  ]

  @Test(arguments: onA + starts)
  func aSlowActionWaitsForAnEarlierActionOnTheQueue(_ slow: Action) async {
    await expectInOrder(Self.stop("b"), slow)
  }

  @Test(arguments: earlier)
  func aResumeWaitsForAnEarlierActionOnItsSession(_ action: Action) async {
    await expectInOrder(action, Self.resumeA)
  }

  /// The actions on a or in its worktree, each slow action, and the actions that can reach another session than they
  /// name. The app can't tell whether c's repository shares its branches with a's.
  nonisolated static let later: [Action] = [
    stop("a"),
    Named("pause a") { $0.pause("a") },
    Named("send a") { $0.send("a", "hello") },
    Named("resume d") { $0.resume("d") },
    Named("send d") { $0.send("d", "hello") },
    Named("ack a") { $0.acknowledge("a") },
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
    new,
    Named("group-suggest") { $0.perform("group-suggest", ["accept": "s1"]) },
    startU,
    Named("done b") { $0.setDone("b", true) },
    Named("run-schedule") { $0.perform("run-schedule", ["schedule": "r1"]) },
    Named("an-op-of-a-later-version b") { $0.perform("an-op-of-a-later-version", ["session": "b"]) },
  ]

  @Test(arguments: later)
  func anActionOnTheResumingSessionWaitsForTheResume(_ action: Action) async {
    await expectInOrder(Self.resumeA, action)
  }

  /// Each row follows a held Resume of a. Every action in it waits apart from the queue: d is inside a's worktree,
  /// an ack can act on the operator, and a slow action waits for every earlier one.
  nonisolated static let waiting: [[Action]] = [
    [stop("a"), Named("send a") { $0.send("a", "hello") }],
    [Named("send d") { $0.send("d", "hello") }, Named("send a") { $0.send("a", "hello") }],
    [
      Named("ack a") { $0.acknowledge("a") }, Named("send b") { $0.send("b", "hello") },
      Named("send c") { $0.send("c", "hello") },
    ],
    [Named("ack a") { $0.acknowledge("a") }, stop("b")],
    [Named("send d") { $0.send("d", "hello") }, Named("ack b") { $0.acknowledge("b") }],
    [Named("ack a") { $0.acknowledge("a") }, Named("resume c") { $0.resume("c") }],
    [Named("send d") { $0.send("d", "hello") }, Named("resume c") { $0.resume("c") }],
    [Named("resume c") { $0.resume("c") }, Named("resume b") { $0.resume("b") }],
    [send("d"), Named("rm c") { $0.delete("c") }, send("c")],
    [send("a"), cleanup("c"), Named("rm e") { $0.delete("e") }],
  ]

  @Test(arguments: waiting)
  func actionsThatWaitApartFromTheQueueKeepTheirOrder(_ actions: [Action]) async {
    await expectEachInTurn([Self.resumeA] + actions)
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
  func anActionAfterAnAckThatWaitsForAResumeWaitsForTheAck(reportOnA: Bool, action: Action) async {
    let name = action.testDescription
    let sbd = HoldingSbd(holding: ["resume a", "ack a"])
    defer { sbd.releaseAll() }
    let model = model(sbd, reportOnA: reportOnA)

    model.resume("a")
    model.acknowledge("a")
    // An ack of the operator's question waits on the queue, so no later request gets through.
    if !reportOnA { await letOthersThrough(model, sbd) }
    action.value(model)
    await settle { sbd.started("resume a") }
    await SwitchboardAppTests.pause()
    #expect(sbd.log.filter { !$0.hasSuffix("repos") } == ["start resume a"])

    sbd.release("resume a")
    await settle { sbd.started("ack a") }
    await SwitchboardAppTests.pause()
    #expect(sbd.started("ack a") && !sbd.started(name))

    sbd.release("ack a")
    await settle { sbd.ended(name) }
    #expect(
      sbd.log.filter { !$0.hasSuffix("repos") }
        == ["start resume a", "end resume a", "start ack a", "end ack a", "start \(name)", "end \(name)"])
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

  /// sbd recreates only a worktree that it made on this Mac. Any other Resume keeps its turn on the queue.
  @Test(arguments: ["host", "no repository", "chat"])
  func aResumeOfASessionWithNoWorktreeHereHoldsTheNextAction(_ why: String) async {
    var s = groupedSession("r", group: nil)
    switch why {
    case "host": s.host = "mini"
    case "chat": s.kind = .chat
    default: s.repo = nil
    }

    await expectInOrder(Named("resume r") { $0.resume("r") }, Self.send("b"), adding: [s])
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

  nonisolated static let afterARefusal: [(Action, Action)] = [
    (resumeA, stop("a")), (removeA, stop("a")),
    (cleanup("a"), stop("a")), (startU, note("u")), (new, send("c")), (new, repos),
  ]

  @Test(arguments: afterARefusal)
  func aRefusedSlowActionLetsTheNextActionRun(_ slow: Action, _ next: Action) async {
    let (refused, name) = (slow.testDescription, next.testDescription)
    let sbd = HoldingSbd(holding: [refused], refusing: [refused])
    defer { sbd.releaseAll() }
    let model = model(sbd)

    slow.value(model)
    next.value(model)
    sbd.release(refused)
    await settle { sbd.ended(name) }

    #expect(sbd.ended(name))
  }

  private func session(_ id: String, in folder: String) -> SessionSummary {
    var s = groupedSession(id, group: nil)
    s.cwd = folder
    return s
  }
}

/// Makes a folder that holds `real/there`, the symlink `alias` to `real`, the symlink `real/there/out` to `real`, and
/// the symlink `direct` to `real/gone`, which doesn't exist. The caller removes it.
private func makeFolders() throws -> String {
  let files = FileManager.default
  let top = try tempFolder()
  try files.createDirectory(atPath: "\(top)/real/there", withIntermediateDirectories: true)
  try files.createSymbolicLink(atPath: "\(top)/alias", withDestinationPath: "\(top)/real")
  try files.createSymbolicLink(atPath: "\(top)/real/there/out", withDestinationPath: "\(top)/real")
  try files.createSymbolicLink(atPath: "\(top)/direct", withDestinationPath: "\(top)/real/gone")
  return top
}

/// Adds `locked`, which the app may not read, with the symlink `locked/link` to `real/gone`.
private func addLockedFolder(in top: String) throws {
  let files = FileManager.default
  try files.createDirectory(atPath: "\(top)/locked", withIntermediateDirectories: true)
  try files.createSymbolicLink(atPath: "\(top)/locked/link", withDestinationPath: "\(top)/real/gone")
  try files.setAttributes([.posixPermissions: 0], ofItemAtPath: "\(top)/locked")
}

private func unlockFolder(in top: String) {
  try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(top)/locked")
}

/// A session on the host mini whose card 7 asks to start a session on this Mac.
private func localStartCaller(_ id: String) throws -> SessionSummary {
  var s = groupedSession(id, group: nil)
  s.host = "mini"
  s.cards = [try cardFixture(7, session: id, kind: .localStart)]
  return s
}

/// What the app takes a request to act on.
@Suite struct ActionReach {
  private func work(_ id: String) -> SessionSummary { groupedSession(id, group: nil) }

  private func reach(_ op: String, _ args: [String: JSON], _ session: SessionSummary) -> ActionOrder.Reach {
    ActionOrder.Reach(op, args.merging(["session": .string(session.id)]) { $1 }, sessions: [session])
  }

  /// The request names no item, so the app can't tell whether sbd acts on the session or on the operator.
  @Test func onlyAnAckCanRunOnTheOperatorInPlaceOfItsSession() {
    let local = work("a")
    #expect(reach("ack", [:], local) == .only(ActionOrder.Target(session: "a", orOperator: true)))
    #expect(reach("ack", ["undo": true], local) == reach("ack", [:], local))
    #expect(reach("send", [:], local) == .only(ActionOrder.Target(session: "a", folder: local.cwd)))
  }

  /// Only `repos` acts on no session. sbd picks the conversation that the others open, and a project's description
  /// is in the prompt of each of its sessions.
  @Test(arguments: ["chat", "manager", "operator", "group-describe", "group-describe-approve", "later-version"])
  func aRequestThatNamesNoSessionCanReachAny(_ op: String) {
    #expect(ActionOrder.Reach(op, ["group": "g"], sessions: [work("a")]) == .any)
    #expect(ActionOrder.Reach("repos", [:], sessions: [work("a")]) != .any)
  }

  /// A session that the app doesn't list has no folder to compare.
  @Test func anUnlistedSessionCanBeAnywhere() {
    #expect(ActionOrder.Reach("send", ["session": "gone"], sessions: [work("a")]) == .any)
  }

  @Test(arguments: [
    Card.Kind.permission, .question, .send, .script, .mcp, .trust, .account, .projectServers,
  ])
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

  /// sbd answers an allow once the new session started, which can take minutes. The start is on this Mac, whatever host
  /// the session that asks runs on.
  @Test func anAllowOfALocalStartCardReachesWhatANewSessionOnThisMacReaches() throws {
    let (caller, local) = (try localStartCaller("m"), work("a"))
    let sessions = [caller, local]
    func reach(_ op: String, _ args: [String: JSON]) -> ActionOrder.Reach {
      ActionOrder.Reach(op, args.merging(["session": "m"]) { $1 }, sessions: sessions)
    }
    let new = ActionOrder.Reach("new", ["path": "/r/a", "branch": "topic"], sessions: sessions)

    #expect(reach("answer", ["card": 7, "behavior": "allow"]) == new)
    #expect(new == .only(ActionOrder.Target(slow: .startsSession(folders: [local.cwd]))))
  }

  /// Only an allow of the listed card starts a session.
  @Test(
    arguments: [
      ("answer", ["card": 7, "behavior": "deny"]), ("answer", ["card": 7]),
      ("answer", ["card": 8, "behavior": "allow"]), ("choose", ["action": "allow"]), ("choose", ["action": "deny"]),
    ] as [(String, [String: JSON])])
  func anyOtherAnswerToALocalStartCardCanReachAnySession(_ op: String, _ args: [String: JSON]) throws {
    let args = args.merging(["session": "m"]) { $1 }

    #expect(ActionOrder.Reach(op, args, sessions: [try localStartCaller("m"), work("a")]) == .any)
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
      try addLockedFolder(in: top)
      defer { unlockFolder(in: top) }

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

  private func inFolders(_ body: (String) throws -> Void) throws {
    let top = try makeFolders()
    defer { try? FileManager.default.removeItem(atPath: top) }
    try body(top)
  }
}
