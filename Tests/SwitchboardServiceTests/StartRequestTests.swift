import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// `new` with a `requestId`: a repeat of a request ends with the one session that the first request made.

private let prompt = "check the deploy"

private func makeCheckout(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let p = gitShell(
    "git init -q -b main . && git commit -q --allow-empty -m first && \(addOfflineOrigin("o/n"))", in: path)
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  try p.run()
  p.waitUntilExit()
  try #require(p.terminationStatus == 0)
}

/// The config of this Mac, whose sessions run no claude or tmux and use a Claude account below `root`.
private func macConfig(_ root: String) throws -> [String: JSON] {
  let account = "\(root)/account"
  try FileManager.default.createDirectory(atPath: account, withIntermediateDirectories: true)
  try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(account)/.claude.json"))
  let own: [String: JSON] = [
    "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "worktreeRoot": .string("\(root)/trees"),
    "claudeConfigDirs": [.string(account)], "sessionNames": ["enabled": false],
  ]
  return offlineConfig.merging(own) { $1 }
}

private func new(_ service: Service, _ args: [String: JSON], origin: RequestOrigin = .mac) -> Response {
  service.handleOnLargeStack(Request(op: "new", args: .object(args)), origin: origin)
}

private func id(_ response: Response) throws -> String {
  try #require(response.result?["id"]?.string, "\(response.error ?? "the answer names no session")")
}

/// The error of a `new` that must fail.
private func failure(_ response: Response) throws -> String {
  try #require(!response.ok, "new answered \(response.result?["id"]?.string ?? "no id")")
  return try #require(response.error)
}

/// The ids of the sessions in the store. It checks that sbd holds the same ones in memory.
private func savedIds(_ service: Service) throws -> [String] {
  let (saved, held) = try service.queue.sync { (try service.store.sessions().map(\.id), Set(service.entries.keys)) }
  #expect(Set(saved) == held)
  return saved
}

/// A `new` that runs while the test goes on.
private final class RunningNew: @unchecked Sendable {
  private let group = DispatchGroup()
  private let lock = NSLock()
  private var response: Response?

  init(_ service: Service, _ args: [String: JSON]) {
    nonisolated(unsafe) let service = service
    group.enter()
    LargeStackThread.start { [self] in
      let answer = service.handle(Request(op: "new", args: .object(args)))
      lock.withLock { response = answer }
      group.leave()
    }
  }

  /// The answer, or nil when none came within the seconds.
  func answer(within seconds: Double) -> Response? {
    guard group.wait(timeout: .now() + seconds) == .success else { return nil }
    return lock.withLock { response }
  }
}

/// A start command whose answer the host loses.
private enum LostPane: String, CaseIterable, CustomTestStringConvertible { case shell, claude }

/// What starts claude later in a session whose first start got no answer, or keeps it stopped.
private enum OwnStart: String, CaseIterable, CustomTestStringConvertible {
  case queuedStart, waitingMessage, pause, pendingPause, box
}

/// A service with the host mini, whose claude is `sleep`, and a checkout there.
private struct StartBench {
  let bench: SiteBench
  let service: Service
  let facts: BoxFacts
  let root: String
  var checkout: String { "\(root)/repo" }

  /// The arguments of a `new` on mini in a worktree of the checkout.
  func args(_ change: [String: JSON] = [:]) -> [String: JSON] {
    [
      "path": .string(checkout), "branch": "b1", "prompt": .string(prompt), "host": "mini", "requestId": "r1",
    ].merging(change) { $1 }
  }

  /// Makes tmux give no answer to the next command that starts the pane. A status of 143 is what the host's timeout
  /// gives.
  func loseNextStart(of pane: LostPane) throws { try bench.set("lose", pane.rawValue) }

  /// How many commands that start the pane sbd sent to tmux, answered or not.
  func starts(of pane: LostPane) -> Int {
    let noted = (try? String(contentsOfFile: "\(bench.home)/starts", encoding: .utf8)) ?? ""
    return noted.split(separator: "\n").filter { $0 == pane.rawValue }.count
  }

  func claudeStarts() -> Int { starts(of: .claude) }

  func launcherPath(_ id: String) -> String { "\(facts.folder)/sessions/\(id)/claude.sh" }

  func launcher(_ id: String) throws -> String { try String(contentsOfFile: launcherPath(id), encoding: .utf8) }

  /// The prompt of each launch of the session that sbd recorded.
  func launchedPrompts(_ id: String) throws -> [String?] {
    try service.queue.sync {
      try service.store.events(session: id, kinds: ["started", "resumed"]).map { $0.data["prompt"]?.string }
    }
  }

  /// Runs a `new` that saves its session and then gets no answer to the start of the pane. Returns the session's id
  /// and removes the launcher that the start may have written.
  func failStart(at pane: LostPane, _ change: [String: JSON] = [:]) throws -> String {
    try loseNextStart(of: pane)
    let error = try failure(new(service, args(change)))
    let saved = try savedIds(service)
    try #require(saved.count == 1)
    #expect(error.contains(saved[0]), "\(error)")
    try? FileManager.default.removeItem(atPath: launcherPath(saved[0]))
    return saved[0]
  }

  // MARK: The checkout's post-checkout hook, which `git worktree add` waits for

  private var gate: String { "\(root)/gate" }

  /// Makes `git worktree add` wait until `releaseWorktrees`, or for about 30 s.
  func holdWorktrees() throws {
    let hooks = "\(checkout)/.git/hooks"
    try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
    try writeStub(
      "\(hooks)/post-checkout",
      """
      echo run >> \(shellQuote(gate)).runs
      for ((i = 0; i < 600; i++)); do
        [ -e \(shellQuote(gate)).open ] && exit 0
        /bin/sleep 0.05
      done
      """)
  }

  func releaseWorktrees() { FileManager.default.createFile(atPath: "\(gate).open", contents: nil) }

  func worktreeAdds() -> Int {
    ((try? String(contentsOfFile: "\(gate).runs", encoding: .utf8)) ?? "").split(separator: "\n").count
  }

  /// Starts a `new`, and sends the same request again while the first one is in `git worktree add`. Returns both
  /// answers, the first request's first.
  func answersOfARepeatDuringTheFirst() throws -> (Response, Response) {
    try holdWorktrees()
    let first = RunningNew(service, args())
    defer {
      releaseWorktrees()
      _ = first.answer(within: 30)
    }
    try #require(waitUntil(seconds: 20) { worktreeAdds() == 1 }, "the first request reached no git worktree add")

    let second = RunningNew(service, args())
    defer {
      releaseWorktrees()
      _ = second.answer(within: 30)
    }
    #expect(second.answer(within: 0.5) == nil, "the repeat did not wait for the first request")
    releaseWorktrees()

    return (try #require(first.answer(within: 40)), try #require(second.answer(within: 40)))
  }
}

private func withStartBench(_ body: (StartBench) throws -> Void) throws {
  let root = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: root) }
  try withReadyService(host: ["claude": "sleep"], config: macConfig(root)) { bench, service, facts in
    // `lose` names the pane whose next start gets no answer. `starts` lists each pane that sbd asked tmux to start.
    try writeStub(
      "\(bench.home)/fake-tmux",
      """
      d=\(shellQuote(bench.home))
      start() {
        echo "$1" >> "$d/starts"
        if [ "$(cat "$d/lose" 2>/dev/null)" = "$1" ]; then rm "$d/lose"; exit 143; fi
      }
      case " $* " in
      *" list-panes "*) cat "$d/panes" 2>/dev/null ;;
      *" new-session "*"-shell -x "*) start shell ;;
      *" new-session "*"-claude -x "*|*" respawn-pane "*) start claude ;;
      *" display-message "*) echo '%1:00' ;;
      esac
      exit 0
      """)
    let b = StartBench(bench: bench, service: service, facts: facts, root: root)
    try makeCheckout(b.checkout)
    try body(b)
  }
}

@Suite struct StartRequestTests {
  // MARK: A repeat while the first request runs

  @Test(.timeLimit(.minutes(2)))
  func aRepeatDuringTheFirstRequestsWorktreeAddGetsTheSameSession() throws {
    try withStartBench { b in
      let (first, second) = try b.answersOfARepeatDuringTheFirst()

      let made = try id(first)
      #expect(try id(second) == made)
      #expect(try savedIds(b.service) == [made])
      #expect(b.worktreeAdds() == 1)
      #expect(b.claudeStarts() == 1)
    }
  }

  /// The repeat finds the session that the first request left behind and finishes its start.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatThatWaitedForAFirstRequestWhoseStartGotNoAnswerStartsClaudeInItsSession() throws {
    try withStartBench { b in
      try b.loseNextStart(of: .claude)

      let (first, second) = try b.answersOfARepeatDuringTheFirst()

      let error = try failure(first)
      let made = try id(second)
      #expect(error.contains(made), "\(error)")
      #expect(try savedIds(b.service) == [made])
      #expect(try b.launchedPrompts(made) == [prompt])
    }
  }

  // MARK: A repeat after a start that got no answer

  /// With `reloaded`, sbd lost what it held in memory of the session between the two requests.
  @Test(.timeLimit(.minutes(2)), arguments: LostPane.allCases, [false, true])
  fileprivate func aRepeatAfterALostStartStartsClaudeWithThePromptInTheSameSession(
    pane: LostPane, reloaded: Bool
  ) throws {
    try withStartBench { b in
      let made = try b.failStart(at: pane)
      if reloaded { try b.service.reload(made) }
      let startsBefore = b.claudeStarts()

      let again = new(b.service, b.args())

      #expect(try id(again) == made)
      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == startsBefore + 1)
      #expect(try b.launcher(made).contains(prompt))
      #expect(try b.launchedPrompts(made) == [prompt])
      if pane == .shell { #expect(b.starts(of: .shell) == 2) }
    }
  }

  /// The open starts claude without the first prompt.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatAfterAnOpenSucceedsOnlyOnceTheFirstPromptWentOut() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .shell)
      let opened = b.service.handleOnLargeStack(
        Request(op: "open", args: ["session": .string(made)]), origin: .mac)
      try #require(opened.ok, "\(opened.error ?? "")")
      try #require(try b.launchedPrompts(made) == [nil])

      #expect(try failure(new(b.service, b.args())).contains(made))
      try onQueue(b.service) { _ = try b.service.recordSent(made, "another text", .queued, by: .you, from: nil) }
      #expect(try failure(new(b.service, b.args())).contains(made))
      try onQueue(b.service) { _ = try b.service.recordSent(made, prompt, .queued, by: .you, from: nil) }
      #expect(try id(new(b.service, b.args())) == made)

      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == 1)
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aRepeatForASessionThatIsBeingDeletedStartsNoShell() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .shell)
      b.service.queue.sync { b.service.removing = [made] }

      let error = try failure(new(b.service, b.args()))

      #expect(error.contains(made), "\(error)")
      #expect(b.starts(of: .shell) == 1)
      #expect(b.claudeStarts() == 0)
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aThirdRequestAfterTheRepeatStartedClaudeStartsNothingMore() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude)
      #expect(try id(new(b.service, b.args())) == made)
      let starts = b.claudeStarts()

      #expect(try id(new(b.service, b.args())) == made)

      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == starts)
    }
  }

  /// The host ran the start and lost only its answer. The pane's child is mini's claude, or another program, as while
  /// the pane's shell still loads.
  @Test(.timeLimit(.minutes(2)), arguments: ["sleep 300", "tail -f /dev/null"])
  func aRepeatWhoseClaudePaneIsLiveStartsNothingMore(child: String) throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude)
      try b.bench.setPanes([("\(made)-claude", try b.bench.tree(child).pane, false)])

      let again = new(b.service, b.args())

      #expect(try id(again) == made)
      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == 1)
      #expect(!FileManager.default.fileExists(atPath: b.launcherPath(made)))
    }
  }

  /// The claude of a dead pane can have had the prompt.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatWhoseClaudePaneIsDeadIsRefusedAndStartsNothing() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude)
      try b.bench.setPanes([("\(made)-claude", 4_242, true)])

      let error = try failure(new(b.service, b.args()))

      #expect(error.contains(made), "\(error)")
      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == 1)
    }
  }

  /// Without a prompt, the dead claude can't have had one.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatWithoutAPromptWhoseClaudePaneIsDeadStartsClaudeAgain() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude, ["prompt": .null])
      try b.bench.setPanes([("\(made)-claude", 4_242, true)])

      #expect(try id(new(b.service, b.args(["prompt": .null]))) == made)

      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == 2)
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aRepeatOfAStartThatSucceededReturnsTheSessionAfterClaudeEnded() throws {
    try withStartBench { b in
      let made = try id(new(b.service, b.args()))
      try b.bench.setPanes([("\(made)-claude", 4_242, true)])

      #expect(try id(new(b.service, b.args())) == made)

      #expect(b.claudeStarts() == 1)
    }
  }

  /// sbd knows only for a box that the first prompt goes out.
  @Test(.timeLimit(.minutes(2)), arguments: OwnStart.allCases)
  fileprivate func aRepeatStartsNothingForASessionThatSomethingElseStartsOrHolds(own: OwnStart) throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude)
      b.service.queue.sync {
        switch own {
        case .queuedStart:
          b.service.entries[made]?.queuedSince = nowMs()
          b.service.entries[made]?.queuedTrigger = .open
        case .waitingMessage: b.service.entries[made]?.pending = [Service.QueuedMessage(text: "a later message")]
        case .pause: b.service.entries[made]?.session.pause = Pause(by: .you, since: 1)
        case .pendingPause:
          b.service.entries[made]?.session.atTurnEnd = Box(.pause(Pause(by: .you, since: 1), requested: 1))
        case .box: b.service.entries[made]?.session.box = Box(BoxRecord(workspace: "w"))
        }
      }

      let again = new(b.service, b.args())
      if own == .box {
        #expect(try id(again) == made)
      } else {
        #expect(try failure(again).contains(made))
      }

      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == 1)
      #expect(!FileManager.default.fileExists(atPath: b.launcherPath(made)))
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [["prompt": "something else"], ["branch": "b2"]] as [[String: JSON]])
  func anEditedRepeatAfterALostStartIsRefusedAndStartsNothing(change: [String: JSON]) throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude)

      let error = try failure(new(b.service, b.args(change)))

      #expect(error.contains(made), "\(error)")
      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == 1)
      #expect(!FileManager.default.fileExists(atPath: b.launcherPath(made)))
    }
  }

  // MARK: A repeat that has no session to return

  @Test(.timeLimit(.minutes(2)))
  func aRepeatAfterAFailureThatSavedNoSessionRunsAfresh() throws {
    try withStartBench { b in
      let late = "\(b.root)/late"
      let args = b.args(["path": .string(late)])
      let error = try failure(new(b.service, args))
      #expect(error.contains(late), "\(error)")
      #expect(try savedIds(b.service).isEmpty)

      try makeCheckout(late)
      let made = try id(new(b.service, args))

      #expect(try savedIds(b.service) == [made])
      #expect(try b.launchedPrompts(made) == [prompt])
    }
  }

  /// A host's request reaches only that host's sessions.
  @Test(.timeLimit(.minutes(2)))
  func aHostsRequestWithTheIdOfASessionOnThisMacMakesItsOwnSession() throws {
    try withStartBench { b in
      let local = try id(new(b.service, b.args(["branch": .null, "host": "local"])))

      let answer = new(b.service, b.args(["branch": .null]), origin: .remote(.host("mini")))

      let made = try id(answer)
      #expect(made != local)
      #expect(answer.result?["host"]?.string == "mini")
      #expect(try id(new(b.service, b.args(["branch": .null]), origin: .remote(.host("mini")))) == made)
      #expect(try Set(savedIds(b.service)) == [local, made])
    }
  }
}

/// The parts of the contract that need no host.
@Suite struct LocalStartRequestTests {
  private func withMac(_ body: (Service, Home, [String: JSON]) throws -> Void) throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let work = "\(root)/work"
    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    try withService(config: macConfig(root)) { service, home in
      try body(service, home, ["path": .string(work), "prompt": .string(prompt), "requestId": "r1"])
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ["prompt": "something else"], ["prompt": .null], ["branch": "b2"], ["name": "another"], ["planMode": true],
    ] as [[String: JSON]])
  func aRepeatWithTheSameIdAndOtherFieldsIsRefusedAndNamesTheSession(change: [String: JSON]) throws {
    try withMac { service, _, args in
      let made = try id(new(service, args))

      let error = try failure(new(service, args.merging(change) { $1 }))

      #expect(error.contains(made), "\(error)")
      #expect(try savedIds(service) == [made])
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [(0, false), (1, true), (100, true), (101, false)])
  func aRequestIdHas1To100Bytes(bytes: Int, taken: Bool) throws {
    try withMac { service, _, args in
      let requestId = String(repeating: "r", count: bytes)
      let answer = new(service, args.merging(["requestId": .string(requestId)]) { $1 })

      #expect(answer.ok == taken, "\(answer.error ?? "")")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aRepeatAfterARestartOfSbdGetsTheSameSession() throws {
    try withMac { service, home, args in
      let made = try id(new(service, args))

      let restarted = try Service(home: home, sbPath: "/usr/bin/true")
      try onLargeStack { try restarted.load() }
      restarted.queue.sync {}

      #expect(restarted.queue.sync { restarted.entries[made]?.session.startRequest } != nil)
      #expect(try id(new(restarted, args)) == made)
      #expect(try savedIds(restarted) == [made])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aRepeatAfterTheSessionsRemovalMakesANewSession() throws {
    try withMac { service, _, args in
      let removed = try id(new(service, args))
      try onQueue(service) { try service.forgetSession(removed, resolving: []) }
      #expect(try savedIds(service).isEmpty)

      let made = try id(new(service, args))

      #expect(made != removed)
      #expect(try savedIds(service) == [made])
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [["r1", "r2"], ["r1", nil], [nil, nil]] as [[String?]])
  func requestsWithoutOneSharedIdMakeTwoSessions(ids: [String?]) throws {
    try withMac { service, _, args in
      let made = try ids.map { requestId -> String in
        var args = args
        args["requestId"] = requestId.map(JSON.string)
        return try id(new(service, args))
      }

      #expect(Set(made).count == 2)
      #expect(try Set(savedIds(service)) == Set(made))
    }
  }
}
