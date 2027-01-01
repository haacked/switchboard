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

  init(_ service: Service, _ args: [String: JSON], origin: RequestOrigin = .mac) {
    nonisolated(unsafe) let service = service
    group.enter()
    LargeStackThread.start { [self] in
      let answer = service.handle(Request(op: "new", args: .object(args)), origin: origin)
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

/// The launches of claude that got no answer before the Claude pane showed a live program.
private enum LostLaunch: String, CaseIterable, CustomTestStringConvertible {
  /// The start's launch, which carried the prompt.
  case start
  /// The start's launch, and then a restart of sbd.
  case startThenReload
  /// The launch of an `open`, which carries no prompt. The start failed at the shell pane before its launch.
  case open
  /// The start's launch, and then the launch of an `open`.
  case startThenOpen
  /// The start's launch, and then a launch that sbd refused before it sent a command, because it couldn't read mini.
  case startThenUnsentLaunch
  /// The start's launch, and then a launch that sbd refused because claude runs.
  case startThenRefusedLaunch
  /// The start's launch, and then a launch whose command tmux answered with an error.
  case startThenFailedLaunch

  var hadThePrompt: Bool {
    [.start, .startThenUnsentLaunch, .startThenRefusedLaunch, .startThenFailedLaunch].contains(self)
  }
}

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

  /// Sends an `open` whose launch of claude gets no answer.
  func loseTheLaunchOfAnOpen(_ id: String) throws {
    try loseNextStart(of: .claude)
    let opened = service.handleOnLargeStack(Request(op: "open", args: ["session": .string(id)]), origin: .mac)
    try? FileManager.default.removeItem(atPath: "\(bench.home)/lose")
    try #require(!opened.ok)
  }

  /// Runs the body while mini gives no answer to the script that writes a launcher, and answers every other script. The
  /// script ends with `mv`, so it exits with the status that the host's timeout gives.
  func losingTheLauncherWrite<T>(_ body: () throws -> T) throws -> T {
    let move = "\(bench.home)/box-bin/mv"
    let lost = "\(bench.home)/launcher-lost"
    try writeStub(
      move, "case $* in *claude.sh.new*) : > \(shellQuote(lost)); exit 143 ;; esac\nexec /bin/mv \"$@\"")
    defer { try? FileManager.default.removeItem(atPath: move) }
    let result = try body()
    try #require(FileManager.default.fileExists(atPath: lost), "sbd wrote no launcher")
    return result
  }

  /// Reads mini's panes, as the reconcile does after a start that got no answer.
  func readPanes() throws {
    let read = try service.readSnapshot(onSite: .host("mini"))
    service.queue.sync { service.install(read, onSite: .host("mini")) }
  }

  // MARK: The read of the panes, which a test can hold

  /// Makes each `list-panes` wait until `releasePaneReads`.
  func holdPaneReads() throws { try bench.set("hold-list", "") }

  func releasePaneReads() { try? FileManager.default.removeItem(atPath: "\(bench.home)/hold-list") }

  var aPaneReadWaits: Bool { FileManager.default.fileExists(atPath: "\(bench.home)/list-waiting") }

  func launcherPath(_ id: String) -> String { "\(facts.folder)/sessions/\(id)/claude.sh" }

  func launcher(_ id: String) throws -> String { try String(contentsOfFile: launcherPath(id), encoding: .utf8) }

  /// The prompt of each launch of the session that sbd recorded.
  func launchedPrompts(_ id: String) throws -> [String?] {
    try service.queue.sync {
      try service.store.events(session: id, kinds: ["started", "resumed"]).map { $0.data["prompt"]?.string }
    }
  }

  /// Runs the session's launcher as its Claude pane would. mini's claude, `sleep`, refuses its arguments and ends.
  func runLauncher(_ id: String) throws {
    let env = ["SB_HOME": facts.folder, "SB_SESSION_ID": id, "HOME": facts.home, "PATH": "/usr/bin:/bin"]
    let r = try runCommand("/bin/sh", ["-c", ". \(shellQuote(launcherPath(id)))"], env: env, timeout: 10)
    try #require(r.stderr.contains("sleep"), "claude did not run: \(r.stderr)")
  }

  /// Runs the body while mini gives no answer to the script that looks for the folder of the first prompt, and answers
  /// every other script.
  func losingTheFirstPromptCheck<T>(_ body: () throws -> T) throws -> T {
    let sh = "\(bench.home)/box-bin/sh"
    let lost = "\(bench.home)/check-lost"
    try FileManager.default.moveItem(atPath: sh, toPath: "\(sh).real")
    defer {
      try? FileManager.default.removeItem(atPath: sh)
      try? FileManager.default.moveItem(atPath: "\(sh).real", toPath: sh)
    }
    try writeStub(
      sh,
      "case $* in *\(RemoteSite.firstPromptFolder)*) : > \(shellQuote(lost)); exit 143 ;; esac\nexec \(shellQuote("\(sh).real")) \"$@\""
    )
    let result = try body()
    try #require(FileManager.default.fileExists(atPath: lost), "sbd did not look for the folder")
    return result
  }

  /// Runs a `new` that saves its session and then gets no answer to the start of the pane. Returns the session's id
  /// and removes the launcher that the start may have written. With `claudeRan`, the pane of that start ran the
  /// launcher first.
  func failStart(at pane: LostPane, _ change: [String: JSON] = [:], claudeRan: Bool = false) throws -> String {
    try loseNextStart(of: pane)
    let error = try failure(new(service, args(change)))
    let saved = try savedIds(service)
    try #require(saved.count == 1)
    #expect(error.contains(saved[0]), "\(error)")
    if claudeRan { try runLauncher(saved[0]) }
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
        if [ "$1" = claude ] && [ -e "$d/fail-claude" ]; then echo "no space for a new pane" >&2; exit 1; fi
      }
      case " $* " in
      *" list-panes "*)
        while [ -e "$d/hold-list" ]; do : > "$d/list-waiting"; /bin/sleep 0.05; done
        cat "$d/panes" 2>/dev/null ;;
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

  /// A person can use one id on this Mac and on mini.
  @Test(.timeLimit(.minutes(2)), arguments: [true, false])
  func aRequestFromTheHostWaitsForTheOneFromThisMacWithItsId(sameSettings: Bool) throws {
    try withStartBench { b in
      try b.holdWorktrees()
      let args = b.args(["branch": .null, "worktree": true])
      let first = RunningNew(b.service, args)
      defer {
        b.releaseWorktrees()
        _ = first.answer(within: 30)
      }
      try #require(waitUntil(seconds: 20) { b.worktreeAdds() == 1 }, "the first request reached no git worktree add")

      let change: [String: JSON] = sameSettings ? [:] : ["prompt": "something else"]
      let second = RunningNew(b.service, args.merging(change) { $1 }, origin: .remote(.host("mini")))
      #expect(second.answer(within: 0.5) == nil, "the host's request did not wait")
      b.releaseWorktrees()

      let made = try id(try #require(first.answer(within: 40)))
      let answer = try #require(second.answer(within: 40))
      if sameSettings {
        #expect(try id(answer) == made)
      } else {
        #expect(try failure(answer).contains(made))
      }
      #expect(try savedIds(b.service) == [made])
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

  /// The open starts claude without the first prompt. After a lost start of the Claude pane, a read shows no pane, so
  /// the open's launch is the one that runs.
  @Test(.timeLimit(.minutes(2)), arguments: LostPane.allCases)
  fileprivate func aRepeatAfterAnOpenSucceedsOnlyOnceTheFirstPromptWentOut(pane: LostPane) throws {
    try withStartBench { b in
      let made = try b.failStart(at: pane)
      if pane == .claude { try b.readPanes() }
      let opened = b.service.handleOnLargeStack(
        Request(op: "open", args: ["session": .string(made)]), origin: .mac)
      try #require(opened.ok, "\(opened.error ?? "")")
      try #require(try b.launchedPrompts(made) == [nil])
      let starts = b.claudeStarts()

      #expect(try failure(new(b.service, b.args())).contains(made))
      try onQueue(b.service) { _ = try b.service.recordSent(made, "another text", .queued, by: .you, from: nil) }
      #expect(try failure(new(b.service, b.args())).contains(made))
      try onQueue(b.service) { _ = try b.service.recordSent(made, prompt, .queued, by: .you, from: nil) }
      #expect(try id(new(b.service, b.args())) == made)

      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == starts)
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

  /// The host ran a launch and lost only its answer, so no saved event says which launch the pane's live program is
  /// from. The pane's child is mini's claude, or another program, as while the pane's shell still loads. Only the
  /// start's launch carried the prompt, and sbd knows that no launch followed it only until it restarts.
  @Test(.timeLimit(.minutes(2)), arguments: LostLaunch.allCases, ["sleep 300", "tail -f /dev/null"])
  fileprivate func aRepeatWhoseClaudePaneIsLiveReturnsTheSessionOnlyWhenTheLostLaunchHadThePrompt(
    lost: LostLaunch, child: String
  ) throws {
    try withStartBench { b in
      let made = try b.failStart(at: lost == .open ? .shell : .claude)
      switch lost {
      case .start: break
      case .startThenReload: try b.service.reload(made)
      case .open:
        try b.loseTheLaunchOfAnOpen(made)
      case .startThenOpen:
        try b.readPanes()
        try b.loseTheLaunchOfAnOpen(made)
      case .startThenUnsentLaunch:
        b.service.queue.sync {
          _ = #expect(throws: HostUnread.self) { try b.service.startClaude(made, prompt: nil, trigger: .open) }
        }
      case .startThenRefusedLaunch: break
      case .startThenFailedLaunch:
        try b.readPanes()
        try b.bench.set("fail-claude", "")
        b.service.queue.sync {
          _ = #expect(throws: APIError.self) { try b.service.startClaude(made, prompt: nil, trigger: .open) }
        }
      }
      let starts = b.claudeStarts()
      try b.bench.setPanes([("\(made)-claude", try b.bench.tree(child).pane, false)])
      if lost == .startThenRefusedLaunch {
        try b.readPanes()
        b.service.queue.sync {
          _ = #expect(throws: APIError.self) { try b.service.startClaude(made, prompt: nil, trigger: .open) }
        }
      }

      let again = new(b.service, b.args())

      if lost.hadThePrompt {
        #expect(try id(again) == made)
      } else {
        #expect(try failure(again).contains(made))
      }
      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == starts)
      #expect(try b.launchedPrompts(made).isEmpty)
    }
  }

  /// The close ends while the repeat reads the host's panes.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatLeavesTheShellClosedThatWasClosedDuringItsRead() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .shell)
      try b.holdPaneReads()
      defer { b.releasePaneReads() }

      let again = RunningNew(b.service, b.args())
      try #require(waitUntil(seconds: 40) { b.aPaneReadWaits }, "the repeat did not read the panes")
      b.service.queue.sync { b.service.entries[made]?.session.shellClosed = true }
      b.releasePaneReads()

      #expect(try id(try #require(again.answer(within: 40))) == made)
      #expect(b.starts(of: .shell) == 1)
      #expect(try b.launchedPrompts(made) == [prompt])
    }
  }

  /// The host gave no answer to the write of the launcher, so sbd sent no command that starts claude. The claude that
  /// runs later is from something else.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatAfterALostLauncherWriteIsRefusedWhenClaudeRuns() throws {
    try withStartBench { b in
      let error = try b.losingTheLauncherWrite { try failure(new(b.service, b.args())) }
      let made = try #require(try savedIds(b.service).first)
      #expect(error.contains(made), "\(error)")
      try #require(b.claudeStarts() == 0)
      try b.bench.setPanes([("\(made)-claude", try b.bench.tree().pane, false)])

      #expect(try failure(new(b.service, b.args())).contains(made))

      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == 0)
    }
  }

  /// sbd drops a read that is older than the start of another pane, and then holds panes without the dead one.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatIsRefusedWhenOnlyItsOwnReadShowsTheDeadClaudePane() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude)
      try b.readPanes()
      try b.bench.setPanes([("\(made)-claude", 4_242, true)])
      b.service.queue.sync { b.service.siteStates[.host("mini")]?.snapshot?.taken = nowMs() + 600_000 }

      #expect(try failure(new(b.service, b.args())).contains(made))

      #expect(b.claudeStarts() == 1)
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

  /// The host's tmux ended after claude got the prompt, so no pane is left. With `reloaded`, sbd lost what it held in
  /// memory of the session between the two requests.
  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func aRepeatAfterClaudeRanAndTmuxEndedIsRefusedAndStartsNothing(reloaded: Bool) throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude, claudeRan: true)
      if reloaded { try b.service.reload(made) }

      let error = try failure(new(b.service, b.args()))

      #expect(error.contains(made) && error.contains("may have had the first prompt"), "\(error)")
      #expect(try savedIds(b.service) == [made])
      #expect(b.claudeStarts() == 1)
    }
  }

  /// Claude gets the prompt and ends with the host's tmux while the repeat reads the host's panes, so the read shows no
  /// pane.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatIsRefusedWhenClaudeGotThePromptDuringItsRead() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude)
      let folder = "\(b.facts.folder)/sessions/\(made)/\(RemoteSite.firstPromptFolder)"
      try #require(!FileManager.default.fileExists(atPath: folder))
      try b.holdPaneReads()
      defer { b.releasePaneReads() }

      let again = RunningNew(b.service, b.args())
      try #require(waitUntil(seconds: 40) { b.aPaneReadWaits }, "the repeat did not read the panes")
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      b.releasePaneReads()

      let error = try failure(try #require(again.answer(within: 40)))
      #expect(error.contains(made) && error.contains("may have had the first prompt"), "\(error)")
      #expect(b.claudeStarts() == 1)
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aRepeatWhoseCheckForTheFirstPromptGotNoAnswerStartsNothing() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude, claudeRan: true)

      let error = try b.losingTheFirstPromptCheck { try failure(new(b.service, b.args())) }

      #expect(error.contains(made), "\(error)")
      #expect(b.claudeStarts() == 1)
    }
  }

  /// A launch without a prompt leaves nothing that holds back a repeat.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatWithoutAPromptAfterClaudeRanAndTmuxEndedStartsClaudeAgain() throws {
    try withStartBench { b in
      let made = try b.failStart(at: .claude, ["prompt": .null], claudeRan: true)

      #expect(try id(new(b.service, b.args(["prompt": .null]))) == made)

      #expect(b.claudeStarts() == 2)
      #expect(try !b.launcher(made).contains(RemoteSite.firstPromptFolder))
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

  /// A box's creation queues the first prompt, so a box whose prompt is queued is the one session that a repeat
  /// returns.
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

      #expect(try failure(new(b.service, b.args())).contains(made))
      if own == .box {
        try onQueue(b.service) { _ = try b.service.recordSent(made, prompt, .queued, by: .you, from: nil) }
        #expect(try id(new(b.service, b.args())) == made)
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

  /// A host and this Mac used one id. This Mac reaches both sessions, in an order that changes from run to run, so
  /// the test repeats with several ids. A host's request names that host, so the two never have the same settings.
  @Test(.timeLimit(.minutes(2)))
  func aRepeatFromThisMacWithAnIdThatAHostAlsoUsedTakesTheSessionWithItsSettings() throws {
    try withStartBench { b in
      for n in 0..<6 {
        let folder = "\(b.root)/w\(n)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let onHost = b.args(["path": .string(folder), "branch": .null, "requestId": .string("q\(n)")])
        let onMac = onHost.merging(["host": "local"]) { $1 }
        let local = try id(new(b.service, onMac))
        let hosted = try id(new(b.service, onHost, origin: .remote(.host("mini"))))
        try #require(hosted != local)

        #expect(try id(new(b.service, onMac)) == local)
        #expect(try id(new(b.service, onHost)) == hosted)
        #expect(try id(new(b.service, onHost, origin: .remote(.host("mini")))) == hosted)
        let edited = try failure(new(b.service, onMac.merging(["prompt": "something else"]) { $1 }))
        #expect(edited.contains([local, hosted].min()!), "\(edited)")
      }
      #expect(try savedIds(b.service).count == 12)
    }
  }
}

/// The parts of the contract that need no host.
@Suite struct LocalStartRequestTests {
  private func withMac(tmux: String? = nil, _ body: (Service, Home, [String: JSON]) throws -> Void) throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let work = "\(root)/work"
    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    var config = try macConfig(root)
    if let tmux {
      try writeStub("\(root)/tmux", "d=\(shellQuote(root))\n\(tmux)")
      config["tmux"] = .string("\(root)/tmux")
    }
    try withService(config: config) { service, home in
      try body(service, home, ["path": .string(work), "prompt": .string(prompt), "requestId": "r1"])
    }
  }

  /// This Mac's tmux fails the first start of a pane, and fails each read of the panes while `no-list` exists.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aRepeatOnThisMacStartsClaudeOnlyAfterItReadThePanes(readFails: Bool) throws {
    let tmux = """
      case " $* " in
      *" list-panes "*) [ -e "$d/no-list" ] && exit 1 ;;
      *" new-session "*)
        echo start >> "$d/starts"
        [ -e "$d/started" ] || { : > "$d/started"; exit 1; } ;;
      esac
      exit 0
      """
    try withMac(tmux: tmux) { service, _, args in
      let root = (try #require(args["path"]?.string) as NSString).deletingLastPathComponent
      let starts = { ((try? String(contentsOfFile: "\(root)/starts", encoding: .utf8)) ?? "").count }
      let error = try failure(new(service, args))
      let made = try #require(try savedIds(service).first)
      #expect(error.contains(made), "\(error)")
      let before = starts()
      if readFails { FileManager.default.createFile(atPath: "\(root)/no-list", contents: nil) }

      let again = new(service, args)

      if readFails {
        #expect(try failure(again).contains(made))
        #expect(starts() == before)
      } else {
        #expect(try id(again) == made)
        #expect(starts() > before)
      }
      #expect(try savedIds(service) == [made])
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
