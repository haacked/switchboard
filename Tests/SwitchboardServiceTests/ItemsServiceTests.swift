import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

private let hosts: [String: JSON] = [
  "mini": ["kind": "ssh", "destination": .string(LinkBench.destination)],
  "other": ["kind": "ssh", "destination": "haacked@other.local"],
]

private let fixtureId = "fixture"
/// Part of the refusal of a caller that isn't the app.
private let appOnly = "only from the Switchboard app"
private let mini = RequestOrigin.remote(.host("mini"))

private func listed(_ id: String, source: String = fixtureId, session: String? = nil) -> WorkItem {
  WorkItem(
    source: source, id: id, title: "Rotate the key", url: "https://example.com/item", caption: [], badges: [],
    status: nil, section: nil, rank: nil, repo: "acme/ledger", createdAt: nil, updatedAt: nil, session: session)
}

/// A detail that Ana holds, so a start of it that passes every check answers `heldBy` and needs no checkout.
private func held(_ id: String, source: String = fixtureId, session: String? = nil) -> WorkItemDetail {
  WorkItemDetail(
    item: listed(id, source: source, session: session), fields: [], body: "The key leaked.",
    holder: WorkItemHolder(name: "Ana", since: nil, isYou: false))
}

private let openAndMine = [
  SourceDescriptor.View(id: "open", title: "Open"), SourceDescriptor.View(id: "mine", title: "Mine"),
]
private let snooze = [SourceDescriptor.Action(id: "snooze", title: "Snooze", confirm: "Snooze this item?")]

/// A source that counts the calls that reach it. A refresh replaces its views with `refreshed`, when it has them.
private final class CountingSource: WorkItemSource {
  struct Calls: Equatable {
    var detail = 0
    var perform = 0
    var refreshAges: [Int64] = []
  }

  private let log = OSAllocatedUnfairLock(initialState: Calls())
  private let shownViews: OSAllocatedUnfairLock<[SourceDescriptor.View]>
  private let refreshed: [SourceDescriptor.View]?
  private let actions: [SourceDescriptor.Action]
  private let title: String
  private let items: [WorkItem]
  /// The one view that lists `items`, or nil when every view does.
  private let onlyView: String?
  private let error: String?
  private let listSource: String
  private let total: Int?
  let id: String
  /// The error of every action, or nil when each one works.
  private let actionError: String?
  private let links: SourceDescriptor.Links?
  private let startNeedsDetail: Bool?
  private let ignoresCase: Bool
  /// Runs in each action, after it is counted.
  private let acting: @Sendable () throws -> Void
  private let answer: @Sendable (String) throws -> WorkItemDetail

  init(
    items: [WorkItem], onlyView: String? = nil, title: String = "Fixture", views: [SourceDescriptor.View] = openAndMine,
    refreshed: [SourceDescriptor.View]? = nil, actions: [SourceDescriptor.Action] = snooze,
    error: String? = nil, listSource: String = fixtureId,
    total: Int? = nil, id: String = fixtureId, actionError: String? = nil, links: SourceDescriptor.Links? = nil,
    startNeedsDetail: Bool? = nil, ignoresCase: Bool = false, acting: @escaping @Sendable () throws -> Void = {},
    answer: @escaping @Sendable (String) throws -> WorkItemDetail
  ) {
    self.items = items
    self.onlyView = onlyView
    self.title = title
    shownViews = OSAllocatedUnfairLock(initialState: views)
    self.refreshed = refreshed
    self.actions = actions
    self.error = error
    self.listSource = listSource
    self.total = total
    self.id = id
    self.actionError = actionError
    self.links = links
    self.startNeedsDetail = startNeedsDetail
    self.ignoresCase = ignoresCase
    self.acting = acting
    self.answer = answer
  }

  var calls: Calls { log.withLock { $0 } }

  var descriptor: SourceDescriptor {
    SourceDescriptor(
      id: id, title: title, symbol: "tray", kind: .builtIn, views: shownViews.withLock { $0 },
      actions: actions, state: .ready, count: nil, runsCode: false, links: links,
      startNeedsDetail: startNeedsDetail)
  }

  func itemId(_ id: String) -> String? { ignoresCase ? id.lowercased() : id }

  func list(view: String) -> WorkItemList {
    WorkItemList(
      source: listSource, view: view, items: onlyView ?? view == view ? items : [], polledAt: 5, error: error,
      total: total)
  }

  func refresh(olderThan ms: Int64) {
    log.withLock { $0.refreshAges.append(ms) }
    if let refreshed { shownViews.withLock { $0 = refreshed } }
  }

  func detail(id: String) throws -> WorkItemDetail {
    log.withLock { $0.detail += 1 }
    return try answer(id)
  }

  func perform(action: String, id: String) throws -> JSON {
    log.withLock { $0.perform += 1 }
    try acting()
    if let actionError { throw APIError(actionError) }
    return ["action": .string(action), "id": .string(id)]
  }
}

/// A git repository with one empty commit.
private func makeRepo(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  for args in [["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "first"]] {
    let identity = ["-c", "user.email=t@example.com", "-c", "user.name=t", "-c", "commit.gpgsign=false"]
    try #require(try runCommand("/usr/bin/git", ["-C", path] + identity + args).status == 0)
  }
}

/// A session on this Mac, or on `host`, that works on the item when `item` names one.
private func worker(_ id: String, host: String? = nil, item: String? = nil, source: String = fixtureId) -> Session {
  var s = Session(id: id, name: "name-\(id)", cwd: "/srv/repo", claudeSessionId: "u-\(id)", created: 5)
  s.host = host
  s.started = true
  s.item = item.map { Box(WorkItemRef(source: source, id: $0, title: "Rotate the key", url: nil)) }
  return s
}

/// A service that never loads, so it starts no tmux server and no claude. Its code lookup takes the test process,
/// outside every pane, as the app. `prepare` runs on the state queue.
func withItemsService(
  hosts: [String: JSON], config extra: [String: JSON] = [:], prepare: (Service) -> Void,
  _ body: (Service) throws -> Void
) throws {
  let config: [String: JSON] = ["claude": "/usr/bin/true", "tmux": "/usr/bin/true"].merging(extra) { $1 }
  try withHostService(hosts: hosts, config: config) { service, _ in
    let folder = try service.trustTestProcessAsTheApp()
    defer { folder.remove() }
    service.queue.sync {
      prepare(service)
      // `sender` reads the installed snapshot, so it stays as the test sets it.
      service.mac.snapshot.taken = .max
    }
    try body(service)
  }
}

/// A service whose one source is `source`, and which holds `sessions`.
private func withItems(
  _ source: CountingSource = CountingSource(items: [listed("SEC-12")]) { held($0) }, sessions: [Session] = [],
  config extra: [String: JSON] = [:], _ body: (Service, CountingSource) throws -> Void
) throws {
  try withItemsService(
    hosts: hosts, config: extra,
    prepare: { service in
      service.itemSources = [fixtureId: source]
      for s in sessions { service.entries[s.id] = Service.Entry(session: s) }
    }
  ) { try body($0, source) }
}

private func ask(
  _ service: Service, _ op: String, _ args: [String: JSON], from origin: RequestOrigin = .mac,
  caller: Caller = testProcessAsApp
) -> Response {
  service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: origin, caller: caller)
}

private func sessionIds(_ service: Service) -> [String] { service.queue.sync { service.entries.keys.sorted() } }

private func startResult(_ response: Response) throws -> ItemStart {
  try JSONCoding.convert(try #require(response.result, "\(response.error ?? "")"), to: ItemStart.self)
}

/// Each op that starts or acts, with arguments that the app's request gets past the caller check with. They claim
/// the user, which no request field can.
private let writes: [(op: String, args: [String: JSON])] = [
  ("items-start", ["source": "fixture", "id": "SEC-12", "by": "you", "insideClaude": false]),
  ("items-do", ["source": "fixture", "id": "SEC-12", "action": "snooze", "by": "you", "insideClaude": false]),
  ("items-release", ["session": "w1", "by": "you", "insideClaude": false]),
]

// MARK: - Who may start or act

@Suite struct ItemsServiceTests {
  /// The control of every refusal below: the app's requests reach the source.
  @Test func theAppsRequestsReachTheSource() throws {
    try withItems(sessions: [worker("w1", item: "SEC-40")]) { service, source throws in
      let start = ask(service, "items-start", writes[0].args)
      let act = ask(service, "items-do", writes[1].args)
      let release = ask(service, "items-release", writes[2].args)

      #expect(try startResult(start).heldBy?.name == "Ana")
      #expect(act.result == ["action": "snooze", "id": "SEC-12"], "\(act.error ?? "")")
      #expect(release.error?.contains("holds no claim on an item") == true, "\(release.error ?? "ok")")
      #expect(source.calls.detail == 1)
      #expect(source.calls.perform == 1)
      #expect(sessionIds(service) == ["w1"])
    }
  }

  @Test(
    arguments: [
      Named("sbd's own code", Caller.inProcess), Named("a client whose pid sbd couldn't read", .client(pid: nil)),
      Named("a terminal", .client(pid: Int(getpid()))),
    ] as [Named<Caller>])
  func aCallerThatIsNotTheAppReachesNoSource(_ caller: Named<Caller>) throws {
    try withItems(sessions: [worker("w1")]) { service, source in
      for (op, args) in writes {
        let response = ask(service, op, args, caller: caller.value)

        #expect(!response.ok, "\(op)")
        #expect(response.error?.contains(appOnly) == true, "\(op): \(response.error ?? "ok")")
      }

      #expect(source.calls == CountingSource.Calls())
      #expect(sessionIds(service) == ["w1"])
    }
  }

  /// The test process is the app's code here too, so only its place below the pane refuses it.
  @Test(arguments: [SessionKind.work, .manager, .chat, .operator], [Pane.claude, .shell])
  func aCallerBelowASessionsPaneReachesNoSource(_ kind: SessionKind, _ pane: Pane) throws {
    try withItems(sessions: [session("w1", kind)]) { service, source in
      service.queue.sync {
        service.mac.snapshot.panes[service.paneName("w1", pane)] = live(Int(getpid()))
      }

      for (op, args) in writes {
        let response = ask(service, op, args)

        #expect(!response.ok, "\(op)")
        #expect(response.error?.contains(appOnly) == true, "\(op): \(response.error ?? "ok")")
      }

      #expect(source.calls == CountingSource.Calls())
      #expect(sessionIds(service) == ["w1"])
    }
  }

  @Test func aHostStartsAndActsOnNothing() throws {
    try withItems(sessions: [worker("w1", host: "mini")]) { service, source in
      let refresh: (op: String, args: [String: JSON]) = ("items-refresh", ["source": "fixture", "view": "open"])
      for (op, args) in writes + [refresh] {
        let bare = args.filter { $0.key != "by" && $0.key != "insideClaude" }
        #expect(!ask(service, op, bare, from: mini, caller: .client(pid: nil)).ok, "\(op)")
      }

      #expect(source.calls == CountingSource.Calls())
      #expect(sessionIds(service) == ["w1"])
    }
  }

  @Test(arguments: [false, true])
  func thePhonePageStartsAndActsOnNothing(_ chosen: Bool) throws {
    try withItems(sessions: [worker("w1")]) { service, source in
      for (op, args) in writes {
        #expect(!ask(service, op, args, caller: .web(device: "phone-1", chosen: chosen)).ok, "\(op)")
      }

      #expect(source.calls == CountingSource.Calls())
      #expect(sessionIds(service) == ["w1"])
    }
  }

  // MARK: The start's checks

  /// Each detail has a holder, so a start that skipped the check would answer `heldBy` and not an error.
  @Test(arguments: [
    Named("another id", held("SEC-13")), Named("another case of the id", held("sec-12")),
    Named("another source", held("SEC-12", source: "issues")), Named("a longer id", held("SEC-12 ")),
  ])
  func aDetailOfAnotherItemStartsNothing(_ other: Named<WorkItemDetail>) throws {
    let answer = other.value
    try withItems(CountingSource(items: [listed("SEC-12")]) { _ in answer }) { service, source in
      let response = ask(service, "items-start", ["source": "fixture", "id": "SEC-12"])

      #expect(!response.ok, "\(response.result?.text ?? "")")
      #expect(source.calls.detail == 1)
      #expect(sessionIds(service).isEmpty)
    }
  }

  /// The source takes nothing over, so sbd refuses the takeover whatever its value is.
  @Test(
    arguments: [
      (["host": 7], "the name of a host"), (["host": true], "the name of a host"),
      (["host": ["mini"]], "the name of a host"), (["host": ""], "needs a host name"),
      (["host": "mini", "path": "/work"], "takes no folder"), (["takeover": true], ""), (["takeover": false], ""),
      (["takeover": .null], ""),
    ] as [([String: JSON], String)])
  func aStartWithAnUnusableTargetOrATakeoverIsRefusedBeforeTheDetail(_ extra: [String: JSON], _ reason: String) throws {
    try withItems { service, source in
      let response = ask(
        service, "items-start", ["source": "fixture", "id": "SEC-12"].merging(extra) { $1 })

      #expect(!response.ok, "\(response.result?.text ?? "")")
      #expect(response.error?.contains(appOnly) == false)
      if !reason.isEmpty { #expect(response.error?.contains(reason) == true, "\(response.error ?? "")") }
      #expect(source.calls.detail == 0)
    }
  }

  /// Someone holds the item, so each start answers the holder before sbd looks at its target.
  @Test(arguments: [.null, "local", "mini", "nowhere"] as [JSON])
  func aHeldItemAnswersItsHolderWhateverTheHost(_ host: JSON) throws {
    try withItems { service, source in
      let response = ask(service, "items-start", ["source": "fixture", "id": "SEC-12", "host": host])

      let result = try startResult(response)
      #expect(result.heldBy != nil)
      #expect(source.calls.detail == 1)
      #expect(sessionIds(service).isEmpty)
    }
  }

  /// Each of these claudeArgs turns a permission check off or keeps `--permission-mode default` from taking effect.
  @Test(arguments: [
    ["--dangerously-skip-permissions"], ["--"], ["--permission-mode", "plan", "--allowedTools"],
    ["--allowedTools", "Bash"],
    ["--model", "opus"], [],
  ])
  func onlyASessionInManualModeLaunchesWithoutClaudeArgs(_ claudeArgs: [String]) throws {
    try withItems(config: ["claudeArgs": .array(claudeArgs.map(JSON.string))]) { service, _ in
      service.queue.sync {
        let saved = LaunchSettings(env: [:], claudeArgs: claudeArgs)
        for settings in [nil, saved] {
          // The user can switch a session to auto mode after it started in manual mode.
          for autoMode in [false, true] {
            var manual = worker("w1")
            (manual.manualMode, manual.autoMode) = (true, autoMode)
            #expect(service.launchClaudeArgs(manual, settings).isEmpty, "autoMode \(autoMode)")
          }
          for manualMode in [nil, false] as [Bool?] {
            var other = worker("w2")
            other.manualMode = manualMode
            #expect(service.launchClaudeArgs(other, settings) == claudeArgs)
          }
        }
      }
    }
  }

  @Test(arguments: [("preset", "nope"), ("group", "nope")])
  func aStartThatNamesAnUnknownPresetOrProjectIsRefusedBeforeTheDetail(_ key: String, _ value: String) throws {
    try withItems { service, source in
      let response = ask(service, "items-start", ["source": "fixture", "id": "SEC-12", key: .string(value)])

      #expect(!response.ok, "\(response.result?.text ?? "")")
      #expect(response.error?.contains("nope") == true, "\(response.error ?? "")")
      #expect(source.calls.detail == 0)
    }
  }

  @Test func anActionThatTheSourceDoesNotListIsRefused() throws {
    try withItems { service, source in
      let response = ask(service, "items-do", ["source": "fixture", "id": "SEC-12", "action": "delete"])

      #expect(!response.ok)
      #expect(response.error?.contains("delete") == true, "\(response.error ?? "")")
      #expect(source.calls.perform == 0)
    }
  }

  /// Swift compares `K-1` and the Kelvin sign's `\u{212A}-1` as equal, so a source would answer one for the other.
  /// sbd takes only an id in its composed form, and two of those are equal only when their scalars are.
  @Test(
    arguments: ["item", "items-start", "items-do"],
    [
      Named("a Kelvin sign", "\u{212A}-1"), Named("a combining accent", "e\u{301}-1"), Named("a NUL", "K\u{0}-1"),
      Named("a leading space", " K-1"), Named("no id", ""),
      Named("over 200 characters", String(repeating: "a", count: 201)),
    ])
  func anIdThatCanNotNameAnItemReachesNoSource(_ op: String, _ id: Named<String>) throws {
    let source = CountingSource(items: [listed("K-1")]) { _ in held("K-1") }
    try withItems(source) { service, source in
      let answer = ask(service, op, ["source": "fixture", "id": .string(id.value), "action": "snooze"])

      #expect(!answer.ok, "\(answer.result?.text ?? "")")
      #expect(answer.error?.contains("name an item by its id") == true, "\(answer.error ?? "ok")")
      #expect(source.calls == CountingSource.Calls())
    }
  }

  @Test(arguments: ["item", "items-start", "items-do"], ["K-1", "\u{E9}-1", "--old", "日本語"])
  func anIdInItsComposedFormReachesTheSource(_ op: String, _ id: String) throws {
    try withItems(CountingSource(items: [listed(id)]) { held($0) }) { service, source in
      let answer = ask(service, op, ["source": "fixture", "id": .string(id), "action": "snooze"])

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(source.calls.detail + source.calls.perform == 1)
    }
  }

  // MARK: The first prompt's size

  /// The body is cut to 64,000 characters, and each can take 4 bytes in the prompt. A preset can name `{body}` any
  /// number of times, and claude's arguments have a size limit. The control rows reach the checkout, which fails.
  @Test(arguments: [
    (1, "<", false), (2, "<", false), (3, "<", true), (5, "<", true), (5, "a", false), (9, "a", true),
    (9, "\u{1F600}", true), (0, "<", false),
  ])
  func aStartWhoseFirstPromptIsTooLongIsRefusedBeforeTheCheckout(_ copies: Int, _ character: String, _ refused: Bool)
    throws
  {
    let body = String(repeating: character, count: 70_000)
    let source = CountingSource(items: [listed("SEC-12")]) { WorkItemDetail(item: listed($0), body: body) }
    let preset: JSON = ["name": "many", "prompt": .string(String(repeating: "{body}", count: copies) + " end")]
    try withItems(source, config: ["issues": ["presets": [preset]]]) { service, source in
      let answer = ask(
        service, "items-start", ["source": "fixture", "id": "SEC-12", "preset": "many", "path": "/nonexistent/repo"])

      #expect(!answer.ok, "\(answer.result?.text ?? "")")
      #expect(answer.error?.contains("first prompt") == refused, "\(answer.error ?? "ok")")
      #expect(source.calls.detail == 1)
      #expect(sessionIds(service).isEmpty)
    }
  }

  // MARK: What a failed start left

  /// The start's error names what stops another start. It says to remove only the session, because someone else can
  /// have made the branch or the folder.
  @Test(arguments: StartLeftover.allCases)
  func theErrorOfAFailedStartNamesWhatItLeft(_ left: StartLeftover) throws {
    let sessions = left == .session ? [worker("wkey7", item: "SEC-12")] : []
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try withItems(sessions: sessions, config: ["worktreeRoot": .string("\(root)/worktrees")]) { service, _ in
      let repo = "\(root)/ledger"
      let branch = "robin/fixture-sec-12-rotate-the-key"
      try makeRepo(repo)
      if left == .branch || left == .worktree {
        try #require(try runCommand("/usr/bin/git", ["-C", repo, "branch", branch]).status == 0)
      }
      let folder = try service.worktreeLocation(repo, branch, at: service.mac).dir
      if left == .worktree || left == .folder {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      }

      let error =
        "\(service.itemStartFailure(APIError("boom"), id: "SEC-12", of: "fixture", repo: repo, branch: branch))"

      #expect(error.contains("boom"), "\(error)")
      #expect(error.contains("wkey7") == (left == .session), "\(error)")
      #expect(error.contains("the branch \(branch)") == (left == .branch || left == .worktree), "\(error)")
      #expect(error.contains("the folder \(folder)") == (left == .worktree || left == .folder), "\(error)")
      #expect(error.contains("Remove the session") == (left == .session), "\(error)")
      if left == .nothing { #expect(error == "boom") }
    }
  }

  /// `new` can make a worktree on the item's branch after `items-start` found the branch free. A session without an
  /// item reuses the worktree of its branch.
  @Test(
    arguments: [
      (.nothing, false), (.nothing, true), (.branch, false), (.branch, true), (.worktree, false), (.worktree, true),
    ] as [(StartLeftover, Bool)])
  func anItemsSessionGetsAWorktreeOfItsOwn(_ there: StartLeftover, _ onAnItem: Bool) throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try withItems(config: ["worktreeRoot": .string("\(root)/worktrees")]) { service, _ in
      let repo = "\(root)/ledger"
      let branch = "robin/fixture-sec-12"
      try makeRepo(repo)
      let plain = NewSession(path: repo, branch: branch)
      let taken = there != .nothing
      if there == .branch { try #require(try runCommand("/usr/bin/git", ["-C", repo, "branch", branch]).status == 0) }
      if there == .worktree { _ = try service.prepareFolder(plain, at: service.mac) }
      let args = onAnItem ? NewSession(path: repo, branch: branch, item: listed("SEC-12").ref) : plain

      let made = Result { try service.prepareFolder(args, at: service.mac) }

      switch made {
      case .success(let folder):
        #expect(!(taken && onAnItem), "\(folder.cwd)")
        #expect(folder.branch == branch)
      case .failure(let error):
        #expect(taken && onAnItem, "\(error)")
        #expect("\(error)".contains(branch), "\(error)")
      }
    }
  }

  // MARK: One session per item

  @Test(arguments: [nil, "mini"] as [String?])
  func aSessionOnTheItemRefusesAStart(_ host: String?) throws {
    try withItems(sessions: [worker("wkey7", host: host, item: "SEC-12")]) { service, source in
      let response = ask(service, "items-start", ["source": "fixture", "id": "SEC-12"])

      #expect(!response.ok, "\(response.result?.text ?? "")")
      #expect(response.error?.contains("wkey7") == true, "\(response.error ?? "")")
      #expect(source.calls.detail == 0)
    }
  }

  @Test(arguments: [
    Named("another item", worker("w1", item: "SEC-13")), Named("another case of the id", worker("w1", item: "sec-12")),
    Named("another source", worker("w1", item: "SEC-12", source: "issues")), Named("no item", worker("w1")),
  ])
  func aSessionOnAnythingElseLeavesTheItemFree(_ other: Named<Session>) throws {
    try withItems(sessions: [other.value]) { service, source throws in
      let response = ask(service, "items-start", ["source": "fixture", "id": "SEC-12"])

      #expect(try startResult(response).heldBy?.name == "Ana")
      #expect(source.calls.detail == 1)
    }
  }

  @Test func sessionWorkingFindsTheSessionByTheExactSourceAndId() throws {
    try withItems(sessions: [worker("w1", item: "SEC-12"), worker("w2")]) { service, _ in
      service.queue.sync {
        #expect(service.sessionWorking(onItem: "SEC-12", of: "fixture") == "w1")
        #expect(service.sessionWorking(onItem: "sec-12", of: "fixture") == nil)
        #expect(service.sessionWorking(onItem: "SEC-12", of: "issues") == nil)
        #expect(service.sessionWorking(onItem: "SEC-1", of: "fixture") == nil)
      }
    }
  }

  /// The first start waits in `detail`, so the second arrives while the first holds the item.
  @Test(.timeLimit(.minutes(1)))
  func aSecondStartOfTheItemIsRefusedWhileTheFirstRuns() throws {
    let entered = DispatchSemaphore(value: 0)
    let gate = DispatchSemaphore(value: 0)
    let source = CountingSource(items: [listed("SEC-12")]) { id in
      entered.signal()
      guard gate.wait(timeout: .now() + 30) == .success else { throw APIError("the gate stayed closed") }
      return held(id)
    }
    try withItems(source) { service, source in
      nonisolated(unsafe) let service = service
      let first = OSAllocatedUnfairLock<Response?>(initialState: nil)
      let done = DispatchSemaphore(value: 0)
      Thread.detachNewThread {
        let response = ask(service, "items-start", ["source": "fixture", "id": "SEC-12"])
        first.withLock { $0 = response }
        done.signal()
      }
      try #require(entered.wait(timeout: .now() + 20) == .success, "the first start never read the detail")

      let second = ask(service, "items-start", ["source": "fixture", "id": "SEC-12"])
      gate.signal()
      try #require(done.wait(timeout: .now() + 20) == .success, "the first start never ended")

      #expect(second.error?.contains("already in flight") == true, "\(second.error ?? "ok")")
      #expect(source.calls.detail == 1)
      #expect(try startResult(try #require(first.withLock { $0 })).heldBy?.name == "Ana")
      gate.signal()
      let third = ask(service, "items-start", ["source": "fixture", "id": "SEC-12"])
      #expect(try startResult(third).heldBy?.name == "Ana")
    }
  }

  @Test func aStartWhoseDetailFailsLeavesTheItemFree() throws {
    let source = CountingSource(items: [listed("SEC-12")]) { _ in throw APIError("the tracker is down") }
    try withItems(source) { service, source in
      for _ in 0..<2 {
        let response = ask(service, "items-start", ["source": "fixture", "id": "SEC-12"])
        #expect(response.error?.contains("the tracker is down") == true, "\(response.error ?? "ok")")
      }

      #expect(source.calls.detail == 2)
    }
  }

  // MARK: `new` with an item

  /// Only `items-start` sets a session's item, so `new` refuses the key from every caller and whatever its value is.
  @Test(
    arguments: [
      Named("the app", (RequestOrigin.mac, testProcessAsApp)), Named("sbd", (.mac, Caller.inProcess)),
      Named("a terminal", (.mac, .client(pid: Int(getpid())))), Named("a host", (mini, .client(pid: nil))),
    ] as [Named<(RequestOrigin, Caller)>],
    [["source": "fixture", "id": "SEC-12", "title": "Rotate the key"], .null, "SEC-12"] as [JSON])
  func newWithAnItemIsRefused(_ sender: Named<(RequestOrigin, Caller)>, _ item: JSON) throws {
    try withItems { service, _ in
      let (origin, caller) = sender.value

      let response = ask(service, "new", ["path": "/nonexistent/repo", "item": item], from: origin, caller: caller)

      #expect(!response.ok)
      #expect(response.error?.contains("item") == true, "\(response.error ?? "")")
      #expect(sessionIds(service).isEmpty)
    }
  }
}

// MARK: - Taking an item over

@Suite struct ItemsTakeoverServiceTests {
  private static let since = "2026-12-01T09:00:00Z"

  private static func ana(_ claim: String? = "C-1", isYou: Bool = false) -> WorkItemHolder {
    WorkItemHolder(name: "Ana", since: since, isYou: isYou, claimId: claim)
  }

  private static func seen(_ name: String = "Ana", since: String? = since, claim: JSON? = nil) -> JSON {
    var seen: [String: JSON] = ["name": .string(name)]
    seen["since"] = since.map(JSON.string)
    seen["claimId"] = claim
    return .object(seen)
  }

  /// The answer to a takeover of an item that `holder` holds.
  private func takeOver(_ holder: WorkItemHolder, _ seen: JSON) throws -> Response {
    let detail = WorkItemDetail(item: listed("SEC-12"), holder: holder)
    let source = CountingSource(items: [listed("SEC-12")], links: .init(takesOver: true)) { _ in detail }
    var response: Response?
    try withItems(source) { service, _ in
      response = ask(service, "items-start", ["source": "fixture", "id": "SEC-12", "takeover": seen])
      #expect(sessionIds(service).isEmpty)
    }
    return try #require(response)
  }

  /// sbd looks for the checkout after it has compared the holders, and this service has none.
  private func wentOn(_ response: Response) -> Bool { response.error?.contains(Followup.missingCheckout) == true }

  @Test(arguments: [
    Named("the same holder", seen(claim: "C-1")), Named("another name", seen("Ana Reed", claim: "C-1")),
    Named("another time", seen(since: "2026-12-02T09:00:00Z", claim: "C-1")),
    Named("no time", seen(since: nil, claim: "C-1")),
  ])
  func aTakeoverOfTheClaimThatTheUserSawGoesOn(_ seen: Named<JSON>) throws {
    let response = try takeOver(Self.ana(), seen.value)

    #expect(wentOn(response), "\(response.error ?? response.result?.text ?? "")")
  }

  @Test(
    arguments: [
      Named("another claim with the same name and time", (ana("C-2"), seen(claim: "C-1"))),
      Named("another case of the claim's id", (ana("c-1"), seen(claim: "C-1"))),
      Named("a claim that is gone", (ana(nil), seen(claim: "C-1"))),
      Named("a request without the claim", (ana(), seen())),
      Named("your own claim", (ana(isYou: true), seen(claim: "C-1"))),
      Named("your own item without a claim", (ana(nil, isYou: true), seen())),
    ] as [Named<(WorkItemHolder, JSON)>])
  func aTakeoverOfAnotherClaimOrYourOwnAnswersTheHolder(
    _ takeover: Named<(WorkItemHolder, JSON)>
  ) throws {
    let (holder, seen) = takeover.value

    let response = try takeOver(holder, seen)

    #expect(try startResult(response).heldBy == holder)
  }

  @Test func aTakeoverIsRefusedWhenSbdCannotTellWhetherTheHolderIsYou() throws {
    var unknown = Self.ana()
    unknown.youNeeds = "Your account"

    let response = try takeOver(unknown, Self.seen(claim: "C-1"))

    #expect(response.error?.contains("Your account") == true, "\(response.error ?? "no error")")
    // Another claim comes first, because the user agreed to take the item from the one that they saw.
    #expect(try startResult(takeOver(unknown, Self.seen(claim: "C-2"))).heldBy == unknown)
    #expect(try startResult(takeOver(unknown, Self.seen())).heldBy == unknown)
  }

  /// The holder that the user saw has the same name and time, and no claim id either.
  @Test(arguments: [
    ana(" C-1"), ana(String(repeating: "c", count: 201)),
    WorkItemHolder(name: "Ana", since: since, claimIsUnusable: true),
  ])
  func aTakeoverOfAClaimWithAnUnusableIdIsRefused(_ holder: WorkItemHolder) throws {
    let response = try takeOver(holder, Self.seen())

    #expect(response.error?.contains("can't use the id of the claim") == true, "\(response.error ?? "no error")")
  }

  @Test(arguments: [7, true, .null, "", ["C-1"]] as [JSON])
  func aClaimThatIsNoTextTakesNothingOver(_ claim: JSON) throws {
    let response = try takeOver(Self.ana(), Self.seen(claim: claim))

    #expect(response.error?.contains("takeover.claimId") == true, "\(response.error ?? "no error")")
  }

  @Test(arguments: [
    (seen(), true), (seen("Bo"), false), (seen(since: "2026-12-02T09:00:00Z"), false), (seen(since: nil), false),
  ])
  func withoutAClaimTheNameAndTheTimeCount(_ seen: JSON, _ goesOn: Bool) throws {
    let holder = Self.ana(nil)

    let response = try takeOver(holder, seen)

    #expect(wentOn(response) == goesOn, "\(response.error ?? response.result?.text ?? "")")
    if !goesOn { #expect(try startResult(response).heldBy == holder) }
  }
}

// MARK: - Conditions

/// Holds a call of a source until the test opens it.
private final class CallGate: Sendable {
  private let entered = DispatchSemaphore(value: 0)
  private let opened = DispatchSemaphore(value: 0)

  func pass() throws {
    entered.signal()
    guard opened.wait(timeout: .now() + 30) == .success else { throw APIError("the gate stayed closed") }
  }

  func waitForCall() throws { try #require(entered.wait(timeout: .now() + 20) == .success, "no call came") }

  func open() { opened.signal() }
}

/// What the state of an item in its tracker allows. The sources here say it in the detail, as a manifest's `when` does.
@Suite struct ItemsConditionServiceTests {
  private static let run = SourceDescriptor.Action(id: "run", title: "Run", needsDetail: true)
  private static let refusal = "the item is snoozed"
  private static let ana = WorkItemHolder(name: "Ana", claimId: "C-1")
  private static let you = WorkItemHolder(name: "Sam", isYou: true, claimId: "C-1")

  private static func detail(
    _ id: String = "SEC-12", holder: WorkItemHolder? = nil, isRefused: Bool = false
  ) -> WorkItemDetail {
    WorkItemDetail(
      item: listed(id), holder: holder, startRefusal: isRefused ? refusal : nil,
      actionRefusals: isRefused ? ["run": refusal] : nil)
  }

  private static func args(_ id: String = "SEC-12", _ extra: [String: JSON] = [:]) -> [String: JSON] {
    ["source": .string(fixtureId), "id": .string(id)].merging(extra) { $1 }
  }

  private static func act(_ service: Service, _ action: String = "run", on id: String = "SEC-12") -> Response {
    ask(service, "items-do", args(id, ["action": .string(action)]))
  }

  // MARK: The order of a start's checks

  enum Outcome: Sendable {
    /// sbd looks for the checkout after these checks, and this service has none.
    case goesOn
    case held
    case refused(String)
  }

  struct StartRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let holder: WorkItemHolder?
    /// The claim that the user agreed to take the item from.
    let takeover: String?
    let isRefused: Bool
    let outcome: Outcome
  }

  static let startRows: [StartRow] = [
    .init(testDescription: "a free item", holder: nil, takeover: nil, isRefused: false, outcome: .goesOn),
    .init(
      testDescription: "a free item in another state", holder: nil, takeover: nil, isRefused: true,
      outcome: .refused(refusal)),
    .init(testDescription: "Ana's item", holder: ana, takeover: nil, isRefused: true, outcome: .held),
    .init(testDescription: "your item", holder: you, takeover: nil, isRefused: true, outcome: .held),
    .init(testDescription: "a takeover", holder: ana, takeover: "C-1", isRefused: true, outcome: .goesOn),
    .init(
      testDescription: "a takeover of another claim", holder: ana, takeover: "C-2", isRefused: true, outcome: .held),
    .init(testDescription: "a takeover of your claim", holder: you, takeover: "C-1", isRefused: true, outcome: .held),
    .init(
      testDescription: "a takeover of a free item", holder: nil, takeover: "C-1", isRefused: true,
      outcome: .refused("no one holds the item")),
  ]

  @Test(arguments: startRows)
  func theHolderCountsBeforeTheState(_ row: StartRow) throws {
    let detail = Self.detail(holder: row.holder, isRefused: row.isRefused)
    let source = CountingSource(
      items: [listed("SEC-12")], links: .init(takesOver: true), startNeedsDetail: true
    ) { _ in detail }
    try withItems(source) { service, _ in
      let takeover: [String: JSON] = row.takeover.map { ["takeover": ["name": "Ana", "claimId": .string($0)]] } ?? [:]

      let response = ask(service, "items-start", Self.args("SEC-12", takeover))

      switch row.outcome {
      case .goesOn: #expect(response.error?.contains(Followup.missingCheckout) == true, "\(response)")
      case .held:
        let start = try startResult(response)
        #expect(start.heldBy == row.holder)
      case .refused(let why): #expect(response.error?.contains(why) == true, "\(response)")
      }
      #expect(sessionIds(service).isEmpty)
    }
  }

  // MARK: Actions

  @Test(arguments: [true, false])
  func anActionReadsTheItemAndRunsOnlyInItsState(_ isRefused: Bool) throws {
    let source = CountingSource(items: [listed("SEC-12")], actions: [Self.run]) { id in
      Self.detail(id, isRefused: isRefused)
    }
    try withItems(source) { service, source in
      let response = Self.act(service)

      #expect(response.ok != isRefused)
      if isRefused { #expect(response.error?.contains(Self.refusal) == true, "\(response.error ?? "ok")") }
      #expect(source.calls == .init(detail: 1, perform: isRefused ? 0 : 1))
    }
  }

  @Test func anActionWhoseReadFailsRunsNothing() throws {
    let source = CountingSource(items: [listed("SEC-12")], actions: [Self.run]) { _ in
      throw APIError("the tracker is down")
    }
    try withItems(source) { service, source in
      #expect(Self.act(service).error?.contains("the tracker is down") == true)
      #expect(source.calls.perform == 0)
    }
  }

  @Test func anActionWithoutAConditionReadsNothing() throws {
    try withItems { service, source in
      #expect(Self.act(service, "snooze").ok)
      #expect(source.calls == .init(detail: 0, perform: 1))
    }
  }

  // MARK: The item's slot

  enum ItemRequest: String, CaseIterable, Sendable {
    case start, run

    func send(_ service: Service, _ id: String) -> Response {
      switch self {
      case .start: ask(service, "items-start", ItemsConditionServiceTests.args(id))
      case .run: ItemsConditionServiceTests.act(service, on: id)
      }
    }
  }

  /// Holds a first request in the source, and gives its answer once `body` ended.
  private func whileHeld(
    _ first: ItemRequest, on id: String, at gate: CallGate, _ service: Service, _ body: () throws -> Void
  ) throws -> Response {
    nonisolated(unsafe) let service = service
    let answer = OSAllocatedUnfairLock<Response?>(initialState: nil)
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      let response = first.send(service, id)
      answer.withLock { $0 = response }
      done.signal()
    }
    do {
      defer { gate.open() }
      try gate.waitForCall()
      try body()
    }
    try #require(done.wait(timeout: .now() + 20) == .success, "the first request never ended")
    return try #require(answer.withLock { $0 })
  }

  /// A source that holds each start in its read, and each run in the action itself.
  private func heldSource(_ first: ItemRequest, _ gate: CallGate, ignoresCase: Bool = false) -> CountingSource {
    CountingSource(
      items: [listed("ab-1")], actions: [Self.run] + snooze, ignoresCase: ignoresCase,
      acting: { if first == .run { try gate.pass() } },
      answer: { id in
        if first == .start { try gate.pass() }
        return Self.detail(id, holder: first == .start ? Self.ana : nil)
      })
  }

  @Test(
    .timeLimit(.minutes(1)), arguments: [(ItemRequest.run, ItemRequest.start), (.start, .run), (.run, .run)],
    ["ab-1", "AB-1"])
  func aRunAndAStartOfOneItemExcludeEachOther(_ requests: (ItemRequest, ItemRequest), _ spelling: String) throws {
    let (first, second) = requests
    let gate = CallGate()
    try withItems(heldSource(first, gate, ignoresCase: true)) { service, source in
      let answer = try whileHeld(first, on: "ab-1", at: gate, service) {
        let before = source.calls
        let refused = second.send(service, spelling)

        #expect(refused.error?.contains("already in flight") == true, "\(refused.error ?? "ok")")
        #expect(source.calls == before)
      }

      #expect(answer.ok, "\(answer.error ?? "")")
    }
  }

  @Test(.timeLimit(.minutes(1))) func anIdInAnotherCaseIsAnotherItemWhenTheCaseCounts() throws {
    let gate = CallGate()
    try withItems(heldSource(.run, gate)) { service, source in
      let answer = try whileHeld(.run, on: "ab-1", at: gate, service) {
        let other = ItemRequest.start.send(service, "AB-1")

        #expect(other.error?.contains("already in flight") != true, "\(other.error ?? "ok")")
        #expect(source.calls.detail == 2)
      }

      #expect(answer.ok, "\(answer.error ?? "")")
    }
  }

  @Test(.timeLimit(.minutes(1))) func anActionWithoutAConditionRunsDuringAStart() throws {
    let gate = CallGate()
    try withItems(heldSource(.start, gate)) { service, source in
      _ = try whileHeld(.start, on: "ab-1", at: gate, service) {
        #expect(Self.act(service, "snooze", on: "ab-1").ok)
        #expect(source.calls.perform == 1)
      }
    }
  }

  @Test(arguments: [true, false]) func aRunThatEndedLeavesTheItemFree(_ fails: Bool) throws {
    let source = CountingSource(
      items: [listed("SEC-12")], actions: [Self.run], actionError: fails ? "the run failed" : nil
    ) { Self.detail($0) }
    try withItems(source) { service, source in
      for _ in 0..<2 { #expect(Self.act(service).ok != fails) }

      #expect(source.calls.perform == 2)
      let start = ItemRequest.start.send(service, "SEC-12")
      #expect(start.error?.contains(Followup.missingCheckout) == true, "\(start.error ?? "ok")")
    }
  }

  // MARK: What the app gets

  /// sbd cleans both answers field by field.
  @Test func theAppLearnsWhatNeedsTheDetailAndWhatTheStateRefuses() throws {
    let refused = "shut\n\u{1B}[31mnow"
    let action = SourceDescriptor.Action(id: "run", title: "Run", needsDetail: true, hasResult: true)
    let source = CountingSource(items: [listed("SEC-12")], actions: [action] + snooze, startNeedsDetail: true) { id in
      WorkItemDetail(item: listed(id), startRefusal: refused, actionRefusals: ["run": refused])
    }
    try withItems(source) { service, _ in
      let sources = try JSONCoding.convert(
        try #require(ask(service, "items-sources", [:]).result), to: [SourceDescriptor].self)
      let detail = try JSONCoding.convert(
        try #require(ask(service, "item", Self.args()).result), to: WorkItemDetail.self)

      #expect(sources.first?.startNeedsDetail == true)
      #expect(sources.first?.actions == [action] + snooze)
      for text in [detail.startRefusal, detail.actionRefusals?["run"]] {
        let text = try #require(text)
        #expect(text.contains("shut") && !text.contains("\n") && !text.contains("\u{1B}"), "\(text)")
      }
    }
  }
}

/// What a start that failed after its checks can leave behind.
enum StartLeftover: CaseIterable, Sendable {
  case nothing, session, branch, worktree, folder
}

// MARK: - Reads

/// `items-sources`, `items`, `item`, and `items-refresh`.
@Suite struct ItemsReadServiceTests {
  private static let ids = ["SEC-1", "SEC-2", "SEC-3", "SEC-4"]

  /// This Mac's `lmac7` works on SEC-1, mini's `mbox4` on SEC-2, and other's `obox9` on SEC-3. No session works on
  /// SEC-4. The source claims a session for each item, which sbd must replace.
  private func withWorkers(_ body: (Service) throws -> Void) throws {
    let source = CountingSource(items: Self.ids.map { listed($0, session: "forged") }) { held($0, session: "forged") }
    let sessions = [
      worker("lmac7", item: "SEC-1"), worker("mbox4", host: "mini", item: "SEC-2"),
      worker("obox9", host: "other", item: "SEC-3"),
    ]
    try withItems(source, sessions: sessions) { service, _ in try body(service) }
  }

  private func list(_ response: Response) throws -> WorkItemList {
    try JSONCoding.convert(try #require(response.result, "\(response.error ?? "")"), to: WorkItemList.self)
  }

  @Test func thisMacSeesTheSessionOfEveryItem() throws {
    try withWorkers { service throws in
      let answer = ask(service, "items", ["source": "fixture", "view": "open"])

      #expect(try list(answer).items.map(\.session) == ["lmac7", "mbox4", "obox9", nil])
    }
  }

  /// The raw answer is checked too, so a session id in any other field also fails.
  @Test func aHostSeesOnlyItsOwnSessionsInTheList() throws {
    try withWorkers { service throws in
      let answer = ask(
        service, "items", ["source": "fixture", "view": "open"], from: mini, caller: .client(pid: nil))

      #expect(try list(answer).items.map(\.session) == [nil, "mbox4", nil, nil])
      let text = answer.result?.text ?? ""
      #expect(!text.contains("lmac7") && !text.contains("obox9") && !text.contains("forged"), "\(text)")
    }
  }

  @Test(arguments: [("SEC-1", nil), ("SEC-2", "mbox4"), ("SEC-3", nil), ("SEC-4", nil)] as [(String, String?)])
  func aHostSeesOnlyItsOwnSessionOnAnItem(_ id: String, _ expected: String?) throws {
    try withWorkers { service in
      let answer = ask(
        service, "item", ["source": "fixture", "id": .string(id)], from: mini, caller: .client(pid: nil))

      let detail = try JSONCoding.convert(
        try #require(answer.result, "\(answer.error ?? "")"), to: WorkItemDetail.self)
      #expect(detail.item.id == id)
      #expect(detail.item.session == expected)
      let text = answer.result?.text ?? ""
      #expect(!text.contains("lmac7") && !text.contains("obox9") && !text.contains("forged"), "\(text)")
    }
  }

  @Test(arguments: [("SEC-1", "lmac7"), ("SEC-3", "obox9"), ("SEC-4", nil)] as [(String, String?)])
  func thisMacSeesTheSessionOfAnItem(_ id: String, _ expected: String?) throws {
    try withWorkers { service in
      let answer = ask(service, "item", ["source": "fixture", "id": .string(id)])

      let detail = try JSONCoding.convert(
        try #require(answer.result, "\(answer.error ?? "")"), to: WorkItemDetail.self)
      #expect(detail.item.session == expected)
    }
  }

  /// The view that lists the item, or nil for an item that no view lists. sbd asks the tracker with this Mac's login,
  /// so a host can't name an item outside the lists.
  @Test(
    arguments: [
      (mini, "open", true), (mini, "mine", true), (mini, nil, false), (.mac, "open", true), (.mac, "mine", true),
      (.mac, nil, true),
    ] as [(RequestOrigin, String?, Bool)])
  func aHostReadsOnlyAnItemThatAViewLists(_ origin: RequestOrigin, _ view: String?, _ reads: Bool) throws {
    let source = CountingSource(items: view == nil ? [listed("SEC-1")] : [listed("SEC-12")], onlyView: view) {
      held($0)
    }
    try withItems(source) { service, source in
      let answer = ask(
        service, "item", ["source": "fixture", "id": "SEC-12"], from: origin,
        caller: origin == .mac ? testProcessAsApp : .client(pid: nil))

      #expect(answer.ok == reads, "\(answer.error ?? "")")
      #expect(source.calls.detail == (reads ? 1 : 0))
      if !reads { #expect(answer.error?.contains("no view of fixture lists") == true, "\(answer.error ?? "")") }
    }
  }

  @Test func aHostLearnsWhyASourceListsNothing() throws {
    let source = CountingSource(items: [], error: "Acme needs your approval") { held($0) }
    try withItems(source) { service, source in
      let answer = ask(
        service, "item", ["source": "fixture", "id": "SEC-12"], from: mini, caller: .client(pid: nil))

      #expect(answer.error == "Acme needs your approval")
      #expect(source.calls.detail == 0)
    }
  }

  @Test func aHostReadsTheSourcesAsThisMacDoes() throws {
    try withItems { service, _ in
      let fromHost = ask(service, "items-sources", [:], from: mini, caller: .client(pid: nil))
      let fromMac = ask(service, "items-sources", [:])

      #expect(fromHost.ok, "\(fromHost.error ?? "")")
      #expect(fromHost.result == fromMac.result)
      #expect(fromMac.result?.array?.map { $0["id"] } == ["fixture"])
    }
  }

  private static let tickets = "acme.tickets"

  /// The source of an extension whose manifest has the link steps.
  private static func ticketSource(_ link: JSON) throws -> ManifestSource {
    let manifest: JSON = [
      "schema": 1, "id": .string(tickets), "name": "Tickets", "version": "1.0.0",
      "server": ["transport": "http", "url": "https://mcp.example.com/mcp", "auth": "none"],
      "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
      "item": ["id": "$.key", "title": "$.name"],
      "detail": ["tool": "read_ticket", "args": ["key": "{item.id}"], "holder": ["name": "$.owner"]],
      "link": link,
    ]
    return ManifestSource(
      try ExtensionManifest(text: manifest.text), InstalledExtension(), folder: "/nonexistent/acme.tickets",
      credential: nil)
  }

  private static func save(_ item: String, _ state: ItemLink.State, _ service: Service) throws {
    let link = ItemLink(
      source: tickets, itemId: item, server: "https://mcp.example.com/mcp", state: state, createdMs: 1)
    try service.queue.sync { try service.store.save(link: link) }
  }

  /// A link source whose end runs `end`.
  private final class EndingSource: ItemLinkSource {
    let end: @Sendable (ItemLink) throws -> LinkOutcome

    init(_ end: @escaping @Sendable (ItemLink) throws -> LinkOutcome) { self.end = end }

    func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome { try end(link) }
  }

  private static func engine(_ service: Service, _ end: @escaping @Sendable (ItemLink) throws -> LinkOutcome)
    -> ItemLinks
  {
    let source = EndingSource(end)
    return ItemLinks(
      service: service,
      ItemLinks.Setup(
        source: tickets, current: { source }, holdsSlot: { _ in false }, session: { _ in nil }, gates: "items",
        needsToken: false, waitsAfterFailedPR: true,
        words: ItemLinks.LinkWords(log: tickets, item: "item", tracker: tickets)))
  }

  /// The extension was removed and added again during the end call, and a new start wrote its own record of the item.
  @Test func anEndDoesNotDeleteTheRecordOfALaterStart() throws {
    try withItems { service, _ in
      try Self.save("T-1", .ending, service)
      let later = ItemLink(
        source: Self.tickets, itemId: "T-1", server: "https://mcp.example.com/mcp", state: .held, createdMs: 2)
      let links = Self.engine(service) { [unowned service] _ in
        try service.queue.sync { try service.store.save(link: later) }
        return .done()
      }

      links.kick()
      links.waitForQueue()

      #expect(try service.queue.sync { try service.store.links(source: Self.tickets) } == [later])
    }
  }

  /// Saves a held link of T-1 with the session `w1`. It ends the link with `end` while a tick's settle waits ahead of
  /// it, so that settle makes the end's first call. It returns how many calls `step` got.
  private static func endBehindATick(
    _ service: Service, step: @escaping @Sendable () throws -> LinkOutcome,
    end: @escaping @Sendable (ItemLinks, ItemLink) throws -> Void
  ) throws -> Int {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let (go, done) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    var link = ItemLink(
      source: tickets, itemId: "T-1", server: "https://mcp.example.com/mcp", state: .held, createdMs: 1)
    link.session = "w1"
    let held = link
    try service.queue.sync { try service.store.save(link: held) }
    let links = engine(service) { _ in
      calls.withLock { $0 += 1 }
      return try step()
    }
    links.queue.async { _ = go.wait(timeout: .now() + 20) }
    links.kick()
    let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
    DispatchQueue.global().async {
      do { try end(links, held) } catch { failure.withLock { $0 = "\(error)" } }
      done.signal()
    }
    let isEnding = waitUntil(seconds: 10) {
      (try? service.queue.sync { try service.store.link(session: "w1") })?.state == .ending
    }
    go.signal()
    try #require(done.wait(timeout: .now() + 20) == .success)
    try #require(isEnding)
    #expect(failure.withLock { $0 } == nil)
    links.waitForQueue()
    return calls.withLock { $0 }
  }

  /// A tick's settle ends the link after the release saved it and before the release settles it.
  @Test func aReleaseSaysThatAnotherSettleEndedTheLinkFirst() throws {
    let answer = OSAllocatedUnfairLock<JSON?>(initialState: nil)
    try withItems(sessions: [worker("w1", item: "T-1", source: Self.tickets)]) { service, _ in
      let calls = try Self.endBehindATick(service, step: { .done() }) { links, _ in
        let said = try links.release(["session": "w1"])
        answer.withLock { $0 = said }
      }

      let note = answer.withLock { $0 }?["note"]?.string
      #expect(note?.contains("already ended") == true, "\(note ?? "no note")")
      #expect(calls == 1)
    }
  }

  @Test func aReleaseDoesNotRepeatTheCallThatFailedInATicksSettle() throws {
    let said = OSAllocatedUnfairLock<String?>(initialState: nil)
    try withItems(sessions: [worker("w1", item: "T-1", source: Self.tickets)]) { service, _ in
      let calls = try Self.endBehindATick(service, step: { throw APIError("no such label") }) { links, _ in
        do { _ = try links.release(["session": "w1"]) } catch { said.withLock { $0 = "\(error)" } }
      }

      let error = said.withLock { $0 }
      #expect(error?.contains("no such label") == true, "\(error ?? "no error")")
      #expect(calls == 1)
    }
  }

  /// The failed call was for the PR of a held link, so its wait doesn't hold up the release.
  @Test func aReleaseDoesNotWaitAfterAPullRequestThatFailedToSend() throws {
    try withItems(sessions: [worker("w1", item: "T-1", source: Self.tickets)]) { service, _ in
      var link = ItemLink(
        source: Self.tickets, itemId: "T-1", server: "https://mcp.example.com/mcp", state: .held, createdMs: 1)
      link.session = "w1"
      try service.queue.sync {
        service.entries["w1"]?.facts.pr = samplePR(headSha: "abc")
        try service.store.save(link: link)
      }
      let calls = OSAllocatedUnfairLock(initialState: 0)
      let links = Self.engine(service) { _ in
        let isFirst = calls.withLock {
          $0 += 1
          return $0 == 1
        }
        if isFirst { throw APIError("busy") }
        return .done()
      }
      links.kick()
      links.waitForQueue()
      try #require(calls.withLock { $0 } == 1)

      let answer = try links.release(["session": "w1"])

      #expect(answer["released"]?.string == "T-1")
      // The release sends the PR again and then ends the link.
      #expect(calls.withLock { $0 } == 3)
      #expect(try service.queue.sync { try service.store.link(session: "w1") } == nil)
    }
  }

  @Test func aRemovalDoesNotRepeatTheCallThatFailedInATicksSettle() throws {
    try withItems(sessions: [worker("w1", item: "T-1", source: Self.tickets)]) { service, _ in
      let calls = try Self.endBehindATick(service, step: { throw APIError("no such label") }) { links, link in
        let ending = try #require(links.removalLink(link, pr: nil))
        // `forgetSession` saves the link and queues its settle in one step of the state queue.
        try links.service.queue.sync {
          try links.service.store.save(link: ending)
          links.releaseRemoved(ending)
        }
      }

      #expect(calls == 1)
    }
  }

  @Test func aChangeDuringAStepLeavesNoWait() throws {
    let tries = OSAllocatedUnfairLock(initialState: 0)
    let engine = OSAllocatedUnfairLock<ItemLinks?>(initialState: nil)
    try withItems { service, _ in
      try Self.save("T-1", .ending, service)
      let links = Self.engine(service) { _ in
        let turn = tries.withLock { count in
          count += 1
          return count
        }
        guard turn == 1 else { return .done() }
        engine.withLock { $0 }?.retryAll()
        throw LinkBlocked(why: "changed")
      }
      engine.withLock { $0 = links }
      defer { engine.withLock { $0 = nil } }

      links.kick()
      links.waitForQueue()
      links.waitForQueue()

      #expect(tries.withLock { $0 } == 2)
      #expect(try service.queue.sync { try service.store.links(source: Self.tickets) }.isEmpty)
    }
  }

  /// The count is about sessions on this Mac, so a host gets 0. A `held` link doesn't wait, and neither does the
  /// `starting` one of a start in flight.
  @Test(
    arguments: [
      (["start": [["tool": "take_ticket"]]], true), (["endMerged": [["tool": "close_ticket"]]], false),
    ] as [(JSON, Bool)])
  func theSourcesCountTheLinksThatWaitForThisMacOnly(_ link: JSON, _ takesOver: Bool) throws {
    let source = try Self.ticketSource(link)
    try withItems { service, _ in
      service.queue.sync { service.itemSources = [Self.tickets: source] }
      for (item, state) in [("T-1", .ending), ("T-2", .starting), ("T-3", .held), ("T-4", .starting)]
        as [(String, ItemLink.State)]
      {
        try Self.save(item, state, service)
      }

      let (fromMac, fromHost) = try service.itemSlots.hold("\(Self.tickets)\nT-4", busy: "busy") {
        (
          ask(service, "items-sources", [:]),
          ask(service, "items-sources", [:], from: mini, caller: .client(pid: nil))
        )
      }

      #expect(fromMac.result?.array?.map { $0["links"] } == [["takesOver": .bool(takesOver), "waiting": 2]])
      #expect(fromHost.result?.array?.map { $0["links"] } == [["takesOver": .bool(takesOver), "waiting": 0]])
    }
  }

  @Test func aSourceWithoutLinkStepsHasNoLinks() throws {
    try withItems { service, _ in
      let answer = ask(service, "items-sources", [:])

      let source = try #require(answer.result?.array?.first?.object)
      #expect(source["links"] == nil)
    }
  }

  /// Anyone on this Mac may read. A terminal and a session's pane are not the app.
  @Test(arguments: ["items-sources", "items", "item", "items-refresh"])
  func aTerminalMayRead(_ op: String) throws {
    try withItems { service, _ in
      let args: [String: [String: JSON]] = [
        "items": ["source": "fixture", "view": "open"], "item": ["source": "fixture", "id": "SEC-12"],
        "items-refresh": ["source": "fixture", "view": "open", "maxAgeSeconds": 0],
      ]

      let answer = ask(service, op, args[op] ?? [:], caller: .client(pid: Int(getpid())))

      #expect(answer.ok, "\(answer.error ?? "")")
    }
  }

  @Test func anUnknownSourceIsAnErrorThatNamesIt() throws {
    try withItems { service, _ in
      for (op, args) in [
        ("items", ["source": "nope", "view": "open"]), ("items-refresh", ["source": "nope", "view": "open"]),
        ("item", ["source": "nope", "id": "SEC-12"]), ("items-start", ["source": "nope", "id": "SEC-12"]),
        ("items-do", ["source": "nope", "id": "SEC-12", "action": "snooze"]),
      ] as [(String, [String: JSON])] {
        let answer = ask(service, op, args)

        #expect(answer.error?.contains("nope") == true, "\(op): \(answer.error ?? "ok")")
      }
    }
  }

  @Test(arguments: ["items", "items-refresh"])
  func anUnknownViewIsAnErrorThatNamesIt(_ op: String) throws {
    try withItems { service, source in
      let answer = ask(service, op, ["source": "fixture", "view": "nope"])

      #expect(answer.error?.contains("nope") == true, "\(answer.error ?? "ok")")
      // A refresh reads first, because the read decides which views the source has.
      #expect(source.calls.refreshAges == (op == "items-refresh" ? [0] : []))
    }
  }

  /// The refresh replaces the one view `open` with `mine`. The answer is for the views of the new read.
  @Test(arguments: [(nil, "mine"), ("mine", "mine"), ("open", nil)] as [(String?, String?)])
  func aRefreshAnswersAViewOfTheNewRead(_ asked: String?, _ answered: String?) throws {
    let source = CountingSource(
      items: [listed("T-1")], views: [.init(id: "open", title: "Open")], refreshed: [.init(id: "mine", title: "Mine")]
    ) { held($0) }
    try withItems(source) { service, _ throws in
      var args: [String: JSON] = ["source": "fixture"]
      args["view"] = asked.map(JSON.string)

      let answer = ask(service, "items-refresh", args)

      if let answered {
        let shown = try list(answer)
        #expect(shown.view == answered)
        #expect(shown.items.map(\.id) == ["T-1"])
      } else {
        #expect(answer.error?.contains("no view open") == true, "\(answer.error ?? "ok")")
      }
    }
  }

  /// Without a refresh, the list is of the views that the source has now.
  @Test(arguments: [(nil, "open"), ("open", "open"), ("mine", nil)] as [(String?, String?)])
  func aListAnswersAViewThatTheSourceHas(_ asked: String?, _ answered: String?) throws {
    let source = CountingSource(
      items: [listed("T-1")], views: [.init(id: "open", title: "Open")], refreshed: [.init(id: "mine", title: "Mine")]
    ) { held($0) }
    try withItems(source) { service, _ throws in
      var args: [String: JSON] = ["source": "fixture"]
      args["view"] = asked.map(JSON.string)

      let answer = ask(service, "items", args)

      let shown = answer.result.flatMap { try? JSONCoding.convert($0, to: WorkItemList.self) }
      #expect(shown?.view == answered, "\(answer.error ?? "ok")")
    }
  }

  // MARK: What a descriptor returns

  /// A view or an action whose id can't name it is one that no request can ask for, so sbd shows neither.
  private static func odd() -> CountingSource {
    CountingSource(
      items: [listed("SEC-12")], title: "Fix\u{0}ture",
      views: [.init(id: "x\u{0}y", title: "Hidden"), .init(id: "open", title: "O\u{1B}[31mpen")],
      actions: [
        .init(id: "sn\u{0}ooze", title: "Hidden"), .init(id: "snooze", title: "Snooze", confirm: "A\u{0}B"),
      ]
    ) { held($0) }
  }

  @Test(arguments: ["items", "items-refresh"])
  func theErrorOfAListIsCleaned(_ op: String) throws {
    let source = CountingSource(items: [], error: "HTTP 500:\n\u{1B}[31mbad\u{0}") { held($0) }
    try withItems(source) { service, _ in
      let answer = ask(service, op, ["source": "fixture"])

      #expect(answer.result?["error"] == "HTTP 500: bad", "\(answer.error ?? "")")
    }
  }

  @Test(arguments: ["items", "items-refresh"], ["fixture", "other"])
  func aListHoldsOnlyRowsOfItsSource(_ op: String, _ listSource: String) throws {
    let source = CountingSource(
      items: [listed("SEC-12"), listed("SEC-13", source: "other")], listSource: listSource
    ) { held($0) }
    try withItems(source, sessions: [worker("w1", item: "SEC-13")]) { service, _ in
      let answer = ask(service, op, ["source": "fixture"])

      #expect(answer.result?["items"]?.array?.compactMap { $0["id"]?.string } == ["SEC-12"], "\(answer.error ?? "")")
      #expect(answer.result?["source"] == "fixture")
      #expect(answer.result?["total"] == 1)
    }
  }

  /// The source lists SEC-12 and two rows that sbd drops. A total over the rows counts items that the source left out.
  @Test(arguments: [(nil, 1), (3, 1), (10, 8), (0, 1), (.min, 1)] as [(Int?, Int)])
  func theTotalLeavesOutTheRowsThatSbdDrops(_ given: Int?, _ total: Int) throws {
    let rows = [listed("SEC-12"), listed("SEC-13", source: "other"), listed("SEC\u{0}14")]
    try withItems(CountingSource(items: rows, total: given) { held($0) }) { service, _ in
      let answer = ask(service, "items", ["source": "fixture"])

      #expect(answer.result?["items"]?.array?.count == 1, "\(answer.error ?? "")")
      #expect(answer.result?["total"] == .number(Double(total)))
      #expect(answer.result?["truncated"] == false)
    }
  }

  @Test func aRowTakesItsSourcesSpelling() throws {
    let source = CountingSource(items: [listed("SEC-12", source: "cafe\u{301}")], id: "caf\u{E9}") { held($0) }
    try withItems(source) { service, _ in
      let answer = ask(service, "items", ["source": "fixture"])

      let spelling = answer.result?["items"]?.array?.first?["source"]?.string.map { Array($0.unicodeScalars) }
      #expect(spelling == Array("caf\u{E9}".unicodeScalars), "\(answer.error ?? "")")
    }
  }

  /// Swift compares the two spellings of é as equal.
  @Test(arguments: [("items", "view"), ("items-refresh", "view"), ("items-do", "action")])
  func theSourceGetsAnIdAsItsDescriptorSpellsIt(_ op: String, _ key: String) throws {
    let source = CountingSource(
      items: [], views: [.init(id: "\u{E9}", title: "E")], actions: [.init(id: "\u{E9}", title: "E")]
    ) { held($0) }
    try withItems(source) { service, _ in
      let answer = ask(service, op, ["source": "fixture", "id": "SEC-12", key: "e\u{301}"])

      let spelling = answer.result?[key]?.string.map { Array($0.unicodeScalars) }
      #expect(spelling == ["\u{E9}"], "\(answer.error ?? "")")
    }
  }

  @Test func theTextOfADescriptorIsCleaned() throws {
    try withItems(Self.odd()) { service, _ in
      let answer = ask(service, "items-sources", [:])

      let source = try #require(answer.result?.array?.first, "\(answer.error ?? "")")
      #expect(source["title"] == "Fixture")
      #expect(source["views"] == [["id": "open", "title": "Open"]])
      #expect(source["actions"] == [["id": "snooze", "title": "Snooze", "confirm": "AB"]])
      #expect(answer.result?.text.contains("\\u0000") == false, "\(answer.result?.text ?? "")")
    }
  }

  @Test(
    arguments: [
      ("items", "view", "open", true), ("items", "view", "x\u{0}y", false), ("items-refresh", "view", "open", true),
      ("items-refresh", "view", "x\u{0}y", false), ("items-do", "action", "snooze", true),
      ("items-do", "action", "sn\u{0}ooze", false),
    ] as [(String, String, String, Bool)])
  func aViewOrAnActionWithAnIdThatCanNotNameItIsNotTheSources(
    _ op: String, _ key: String, _ value: String, _ answers: Bool
  ) throws {
    try withItems(Self.odd()) { service, source in
      let answer = ask(service, op, ["source": "fixture", "id": "SEC-12", key: .string(value)])

      #expect(answer.ok == answers, "\(answer.error ?? "ok")")
      #expect(source.calls.perform == (op == "items-do" && answers ? 1 : 0))
    }
  }

  @Test(arguments: ["items", "items-refresh"])
  func withoutAViewTheFirstViewIsRead(_ op: String) throws {
    try withItems { service, _ throws in
      #expect(try list(ask(service, op, ["source": "fixture"])).view == "open")
    }
  }

  // MARK: What a source returns

  /// A source passes on its tracker's text, so sbd cleans it on every read.
  @Test(arguments: ["items", "items-refresh", "item"])
  func theTextOfASourceIsCleaned(_ op: String) throws {
    var raw = listed("SEC-12")
    raw.title = "Ro\u{1B}]0;owned\u{7}tate"
    raw.url = "javascript:alert(1)"
    raw.repo = "../ledger"
    let detail = WorkItemDetail(item: raw, body: "one\u{0}two")
    try withItems(CountingSource(items: [raw]) { _ in detail }) { service, _ in
      let answer = ask(service, op, ["source": "fixture", "id": "SEC-12"])

      let result = try #require(answer.result, "\(answer.error ?? "")")
      let item = try #require(op == "item" ? result["item"] : result["items"]?.array?.first)
      #expect(item["id"] == "SEC-12")
      #expect(item["url"] == nil && item["repo"] == nil, "\(item.text)")
      let title = try #require(item["title"]?.string)
      #expect(title.hasSuffix("tate") && !title.unicodeScalars.contains { $0.value < 0x20 }, "\(title)")
      if op == "item" { #expect(result["body"] == "onetwo", "\(result.text)") }
    }
  }

  /// An error can quote the tracker's text too.
  @Test(arguments: ["item", "items-do"])
  func theErrorOfASourceIsCleaned(_ op: String) throws {
    let raw = "HTTP 500:\n\u{1B}[31mbad\u{0}"
    let source = CountingSource(items: [], actionError: raw) { _ in throw APIError(raw) }
    try withItems(source) { service, _ in
      let answer = ask(service, op, ["source": "fixture", "id": "SEC-12", "action": "snooze"])

      #expect(answer.error == "HTTP 500: bad", "\(answer.result?.text ?? "")")
    }
  }

  /// The last item is over the cap, so its view is one item larger than the list.
  @Test(arguments: [0, 1])
  func aListIsCutAtTheCapAndSaysSo(_ over: Int) throws {
    let items = (0..<WorkItems.maxItems + over).map { listed("SEC-\($0)") }
    try withItems(CountingSource(items: items) { held($0) }) { service, _ in
      let list = try list(ask(service, "items", ["source": "fixture"]))

      #expect(list.items.map(\.id) == items.prefix(WorkItems.maxItems).map(\.id))
      #expect(list.truncated == (over > 0))
      #expect(list.total == items.count)
    }
  }

  /// Equal ranks and unranked items keep the source's order. A rank that a JSON number can't hold counts as none.
  @Test(arguments: ["items", "items-refresh"])
  func aLowerRankComesFirstAndAnItemWithoutOneLast(_ op: String) throws {
    let ranks: [(id: String, rank: Int?)] = [
      ("none-1", nil), ("min", .min), ("largest", (1 << 53) - 1), ("three-1", 3), ("one", 1), ("none-2", nil),
      ("too-large", 1 << 53), ("three-2", 3), ("negative", -2), ("max", .max), ("zero", 0), ("none-3", nil),
    ]
    let items = ranks.map { row in
      var item = listed(row.id)
      item.rank = row.rank
      return item
    }
    try withItems(CountingSource(items: items) { held($0) }) { service, _ in
      let answer = try list(ask(service, op, ["source": "fixture"]))

      #expect(
        answer.items.map(\.id) == [
          "negative", "zero", "one", "three-1", "three-2", "largest", "none-1", "min", "none-2", "too-large", "max",
          "none-3",
        ])
    }
  }

  /// The source lists the ranked item last, one past the cap. A rank that sbd drops doesn't move it.
  @Test(arguments: [(5, true), (.min, false)] as [(Int, Bool)])
  func theCutKeepsTheItemsWithTheLowestRanks(_ rank: Int, _ stays: Bool) throws {
    var items = (0..<WorkItems.maxItems).map { listed("SEC-\($0)") }
    var last = listed("last")
    last.rank = rank
    items.append(last)
    let ids = items.map(\.id)
    try withItems(CountingSource(items: items) { held($0) }) { service, _ in
      let answer = try list(ask(service, "items", ["source": "fixture"]))

      let expected = stays ? ["last"] + ids.prefix(WorkItems.maxItems - 1) : Array(ids.prefix(WorkItems.maxItems))
      #expect(answer.items.map(\.id) == expected)
      #expect(answer.truncated)
      #expect(answer.total == ids.count)
    }
  }

  /// Without the check, the other item would carry the session of the item that the request names.
  @Test func aReadThatAnswersAnotherItemIsAnError() throws {
    try withItems(CountingSource(items: []) { _ in held("SEC-13") }, sessions: [worker("w1", item: "SEC-12")]) {
      service, _ in
      let answer = ask(service, "item", ["source": "fixture", "id": "SEC-12"])

      #expect(!answer.ok, "\(answer.result?.text ?? "")")
    }
  }

  @Test func aListReadsNoDetailAndDoesNotRefresh() throws {
    try withItems { service, source in
      #expect(ask(service, "items", ["source": "fixture", "view": "open"]).ok)
      #expect(ask(service, "items-sources", [:]).ok)

      #expect(source.calls == CountingSource.Calls())
    }
  }

  @Test func theRefreshPassesTheAgeInMilliseconds() throws {
    try withItems { service, source in
      let answer = ask(service, "items-refresh", ["source": "fixture", "view": "open", "maxAgeSeconds": 30])

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(source.calls.refreshAges == [30_000])
    }
  }

  /// A Double that Int64 can't hold stops the process when sbd converts it.
  @Test(arguments: [(1e17, 9_223_372_036_854_775_000), (-1e17, 0), (1e300, 0)] as [(Double, Int64)])
  func aRefreshWithAnAgeFarFromZeroAnswers(_ seconds: Double, _ age: Int64) throws {
    try withItems { service, source in
      let answer = ask(
        service, "items-refresh", ["source": "fixture", "view": "open", "maxAgeSeconds": .number(seconds)])

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(source.calls.refreshAges == [age])
    }
  }
}

// MARK: - What a manifest says about ids and hosts

/// A credential that works and counts the reads of the Keychain.
private final class CountingCredential: ExtensionCredential {
  private let count = OSAllocatedUnfairLock(initialState: 0)

  var loads: Int { count.withLock { $0 } }
  var blocked: SourceDescriptor.State? { nil }
  var isSet: Bool { true }
  var isUnknown: Bool { false }
  var signIn: SignInProgress? { nil }
  func load() { count.withLock { $0 += 1 } }
  func header() throws -> (name: String, value: String, secret: String) { ("X-Acme-Key", "tok_FAKE", "tok_FAKE") }
  func rejected(_ secret: String, afterRetry: Bool) -> Bool { false }
}

@Suite struct ItemsManifestServiceTests {
  /// A service with the approved source of the manifest. Port 1 refuses every connection. The manifest has no detail
  /// tool, so a request for an item that no row names answers "no item" without a call.
  private func withTickets(
    item: [String: JSON] = [:], _ changes: [String: JSON] = [:], sessions: [Session] = [],
    _ body: (Service, CountingCredential) throws -> Void
  ) throws {
    let credential = CountingCredential()
    let base: [String: JSON] = [
      "server": ["transport": "http", "url": "http://127.0.0.1:1/mcp", "auth": "none"],
      "item": .object(["id": "$.key", "title": "$.name"].merging(item) { $1 }),
      "actions": [["id": "close", "title": "Close", "tool": "close_ticket", "args": ["key": "{item.id}"]]],
    ]
    let json = SampleExtension.json(base.merging(changes) { $1 })
    let manifest = try ExtensionManifest(text: json.text, allowLoopback: true)
    let source = ManifestSource(
      manifest, InstalledExtension(approved: manifest.permissions.hash), folder: "/nonexistent/acme.tickets",
      credential: credential)
    try withItems(sessions: sessions) { service, _ in
      service.queue.sync { service.itemSources = [SampleExtension.id: source] }
      try body(service, credential)
    }
  }

  private static func args(_ id: String) -> [String: JSON] {
    ["source": .string(SampleExtension.id), "id": .string(id), "action": "close"]
  }

  // MARK: Hosts

  /// A host must not learn that the source exists, so it gets the answer for an unknown one.
  @Test(arguments: ["items", "item"])
  func aHostGetsNothingFromAHiddenSource(_ op: String) throws {
    try withTickets(["hostsMayRead": false]) { service, credential in
      var unknown = Self.args("T-1")
      unknown["source"] = "acme.nope"

      let hidden = ask(service, op, Self.args("T-1"), from: mini, caller: .client(pid: nil))
      let missing = ask(service, op, unknown, from: mini, caller: .client(pid: nil))

      #expect(!hidden.ok)
      #expect(
        hidden.error == missing.error?.replacingOccurrences(of: "acme.nope", with: SampleExtension.id),
        "\(hidden.error ?? "ok")")
      #expect(credential.loads == 0)
    }
  }

  @Test(arguments: [(nil, true), (true, true), (false, false)] as [(JSON?, Bool)])
  func onlyAManifestThatSaysSoHidesItsSourceFromHosts(_ value: JSON?, _ isShown: Bool) throws {
    try withTickets(value.map { ["hostsMayRead": $0] } ?? [:]) { service, _ in
      let fromHost = ask(service, "items-sources", [:], from: mini, caller: .client(pid: nil))
      let fromMac = ask(service, "items-sources", [:])

      #expect(fromHost.result?.array?.map { $0["id"] } == (isShown ? [.string(SampleExtension.id)] : []))
      #expect(fromMac.result?.array?.map { $0["id"] } == [.string(SampleExtension.id)])
    }
  }

  // MARK: Ids

  @Test(
    arguments: ["item", "items-start", "items-do"],
    ["T-1", "ab cd", "../ab", "ab_1", String(repeating: "a", count: 65)])
  func anIdOutsideThePatternIsRefusedBeforeTheKeyIsRead(_ op: String, _ id: String) throws {
    try withTickets(item: ["idPattern": "hex"]) { service, credential in
      let refused = ask(service, op, Self.args(id))

      #expect(!refused.ok)
      #expect(refused.error?.contains("no item") == false, "\(refused.error ?? "ok")")
      #expect(credential.loads == 0)

      let good = ask(service, op, Self.args("ab-1"))
      #expect(!good.ok && credential.loads > 0, "an id inside the pattern gets past the check")
    }
  }

  @Test(arguments: [(true, "ab-1"), (false, "AB-1")])
  func aRequestsIdIsInLowerCaseOnlyWhenTheCaseDoesNotCount(_ ignoresCase: Bool, _ id: String) throws {
    try withTickets(item: ["idIgnoresCase": .bool(ignoresCase)]) { service, _ in
      let answer = ask(service, "item", Self.args("AB-1"))

      #expect(answer.error?.contains("no item \(id) in") == true, "\(answer.error ?? "ok")")
    }
  }

  /// An update turned `idIgnoresCase` on after the session started.
  @Test(arguments: [true, false])
  func aSessionSavedInAnotherCaseStillWorksOnTheItem(_ ignoresCase: Bool) throws {
    let session = worker("w1", item: "AB-1", source: SampleExtension.id)
    try withTickets(item: ["idIgnoresCase": .bool(ignoresCase)], sessions: [session]) { service, _ in
      let answer = ask(service, "items-start", Self.args("ab-1"))

      #expect(answer.error?.contains("already works on this item") == ignoresCase, "\(answer.error ?? "ok")")
      let found = service.queue.sync { service.sessionWorking(onItem: "AB-1", of: SampleExtension.id) }
      #expect(found == "w1", "the session's own link asks with the id as it was saved")
    }
  }

  /// Each session's link asks for its own session, so the end of the other one must not release it.
  @Test func twoSessionsSavedUnderTwoSpellingsKeepTheirOwn() throws {
    let sessions = [("w1", "AB-1"), ("w2", "ab-1"), ("w3", "Ab-1")].map {
      worker($0.0, item: $0.1, source: SampleExtension.id)
    }
    try withTickets(item: ["idIgnoresCase": true], sessions: sessions) { service, _ in
      let found = service.queue.sync {
        ["AB-1", "ab-1", "Ab-1"].map { service.sessionWorking(onItem: $0, of: SampleExtension.id) }
      }

      #expect(found == ["w1", "w2", "w3"])
    }
  }

  /// sbd still has to tell the tracker about a session that is gone, whose link an update left in the old spelling.
  @Test(arguments: [true, false])
  func aLinkSavedInAnotherCaseStopsAStart(_ ignoresCase: Bool) throws {
    try withTickets(item: ["idIgnoresCase": .bool(ignoresCase)]) { service, _ in
      let source = try #require(service.itemSources[SampleExtension.id])
      let links = try #require(service.links(of: SampleExtension.id))
      let link = ItemLink(
        source: SampleExtension.id, itemId: "AB-1", server: "http://127.0.0.1:1/mcp", state: .ending, createdMs: 1)
      try service.queue.sync { try service.store.save(link: link) }

      func check() throws { try links.requireNoRecord { source.itemId($0) == "ab-1" } }

      if ignoresCase { #expect(throws: APIError.self) { try check() } } else { try check() }
    }
  }

  /// Two spellings of one id would otherwise start two sessions on one item.
  @Test(arguments: [true, false])
  func aSessionOnTheItemRefusesAStartInAnotherCase(_ ignoresCase: Bool) throws {
    let session = worker("w1", item: "ab-1", source: SampleExtension.id)
    try withTickets(item: ["idIgnoresCase": .bool(ignoresCase)], sessions: [session]) { service, _ in
      let answer = ask(service, "items-start", Self.args("AB-1"))

      #expect(!answer.ok)
      #expect(answer.error?.contains("already works on this item") == ignoresCase, "\(answer.error ?? "ok")")
    }
  }
}
