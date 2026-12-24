import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let sessionId = "s1"
private let operatorId = "op1"
private let ghost = Wait.SessionTarget(id: "sgone1", name: "gone")
private let importable = "0f0e0d0c-1111-4222-8333-444455556666"

/// A `Service` in a temporary home that never loads. Scripts in the home stand in for tmux, claude, and docket, and the
/// config names one Claude account, inside the home.
private final class SaveBench {
  let home: Home
  let service: Service
  let account: String
  let folder: String
  private let tmuxLog: String

  init() throws {
    home = Home(path: try makeShortTempFolder())
    account = "\(home.path)/account"
    folder = "\(home.path)/work"
    tmuxLog = "\(home.path)/tmux.log"
    for path in [account, folder] {
      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    try "{}".write(toFile: "\(account)/.claude.json", atomically: true, encoding: .utf8)
    let agents: JSON = [["sessionId": .string(importable), "cwd": .string(folder), "name": "outside"]]
    let review = #"{"pull_request": "o/r#1", "url": "https://github.com/o/r/pull/1", "state": "reviewing"}"#
    let claude = try SaveBench.script(
      "claude", in: home, "[ \"$1\" = agents ] || exit 1\ncat <<'END'\n\(agents.text)\nEND")
    let tmux = try SaveBench.script("tmux", in: home, "printf '%s\\n' \"$*\" >> '\(tmuxLog)'")
    let docket = try SaveBench.script(
      "docket", in: home,
      """
      while read -r line; do
        case "$line" in
          *'"initialize"'*) echo '{"jsonrpc": "2.0", "id": 1, "result": {}}' ;;
          *list_reviews*) echo '{"jsonrpc": "2.0", "id": 2, "result": {"structuredContent": {"reviews": [\(review)]}}}' ;;
        esac
      done
      """)
    let config: JSON = [
      "claude": .string(claude), "tmux": .string(tmux), "docket": ["path": .string(docket)],
      "claudeConfigDirs": [.string(account)], "codexHomes": [],
      "github": ["gh": "/usr/bin/false", "url": "http://127.0.0.1:9", "pollSeconds": 0],
      "gitlab": ["glab": "/usr/bin/false"], "depot": ["enabled": false], "trunk": ["path": "/usr/bin/false"],
      "env": ["SHELL": "/bin/sh", "DOCKET_HOME": .string(home.path)],
    ]
    try config.text.write(toFile: home.config, atomically: true, encoding: .utf8)
    service = try Service(home: home, sbPath: "/usr/bin/true")
  }

  deinit { try? FileManager.default.removeItem(atPath: home.path) }

  private static func script(_ name: String, in home: Home, _ body: String) throws -> String {
    let path = "\(home.path)/\(name)-stub"
    try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
  }

  /// A work session that started, whose launch settings are the config's.
  func work(_ id: String = sessionId) -> Session {
    var s = Session(id: id, name: "work-\(id)", cwd: folder, claudeSessionId: "c-\(id)", created: 5)
    s.started = true
    s.claudeConfigDir = account
    s.launchSettings = service.config.launchSettings
    return s
  }

  /// Saves the session to the store and adds it to the service.
  func add(_ session: Session) throws {
    try service.queue.sync { try service.addEntry(session) }
  }

  func current(_ id: String = sessionId) -> Session? { service.queue.sync { service.entries[id]?.session } }

  func events(_ id: String = sessionId, _ kinds: [String]? = nil) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: id, kinds: kinds) }
  }

  /// Runs the service's tick. It keeps the panes that the service's snapshot holds, because the stub tmux lists none.
  func tick() throws {
    let service = self.service
    service.queue.sync { service.mac.snapshot.taken = .max }
    try onLargeStack { service.tick() }
  }

  /// How many times sbd started the session's Claude pane.
  func launches() throws -> Int {
    guard FileManager.default.fileExists(atPath: tmuxLog) else { return 0 }
    return try String(contentsOfFile: tmuxLog, encoding: .utf8).split(separator: "\n")
      .filter { $0.contains(" new-session ") && $0.contains(" -s \(sessionId)-claude ") }.count
  }
}

private func dueWait(_ then: Wait.Then) -> Wait { Wait(id: "w1", kind: .date, until: 1, created: 0, then: then) }

private func dueAction(_ kind: WaitAction.Kind, subject: Wait.SessionTarget? = nil) -> Wait {
  var wait = dueWait(.resume)
  wait.note = "the note"
  wait.action = WaitAction(kind: kind)
  wait.session = subject
  return wait
}

private func isRefusedSave(_ answer: Response) -> Bool {
  !answer.ok && answer.error?.contains(refusedSave) == true
}

// MARK: Requests

/// A request that changes a stored session, and what the session holds before it.
struct RefusedChange: Sendable, CustomTestStringConvertible {
  let op: String
  var args: [String: JSON] = [:]
  var paused = false
  var waits: [Wait]?

  var testDescription: String { op }

  static let all: [RefusedChange] = [
    RefusedChange(op: "pause", args: ["reason": "later"]),
    RefusedChange(op: "resume", paused: true),
    RefusedChange(op: "pause-reminder", args: ["clear": true], paused: true),
    RefusedChange(op: "done"),
    RefusedChange(op: "rename", args: ["name": "another"]),
    RefusedChange(op: "note", args: ["text": "remember"]),
    RefusedChange(op: "highlight"),
    RefusedChange(op: "schedule", args: ["every": "30m", "prompt": "look"]),
    RefusedChange(op: "wait", args: ["kind": "date", "until": "2h"]),
    RefusedChange(op: "clear-wait", waits: [dueWait(.notify)]),
    RefusedChange(op: "resolve-wait", args: ["outcome": "it passed"], waits: [dueWait(.notify)]),
  ]
}

/// A request whose session save the store refuses changes nothing.
@Suite struct RefusedRequestTests {
  @Test(arguments: RefusedChange.all)
  func aRefusedRequestLeavesTheSessionAsItWas(_ request: RefusedChange) throws {
    let b = try SaveBench()
    var before = b.work()
    if request.paused { before.pause = Pause(by: .you, since: 1, remindAt: 2) }
    before.waits = request.waits
    try b.add(before)
    try refuseSessionSaves(b.home)

    let answer = b.service.handleOnLargeStack(
      Request(op: request.op, args: .object(request.args.merging(["session": .string(sessionId)]) { $1 })))

    #expect(isRefusedSave(answer), "\(answer)")
    #expect(b.current() == before)
    let events = try b.events().map(\.kind)
    #expect(events.isEmpty, "\(events)")
  }

  /// The child stands in for the session's claude.
  private func withRunningClaude(_ body: (SaveBench, Process) throws -> Void) throws {
    try withSleepingChild { child in
      let b = try SaveBench()
      try b.add(b.work())
      let pid = Int(child.processIdentifier)
      b.service.queue.sync {
        b.service.mac.snapshot.panes[b.service.paneName(sessionId, .claude)] = live(pid)
        b.service.mac.snapshot.claudePids[sessionId] = pid
        b.service.mac.snapshot.taken = .max
        // sbd sends no stop to a claude that it doesn't know as live.
        _ = b.service.record(sessionId, "SessionStart", ["session_id": .string("c-\(sessionId)")])
        // A pause stops claude at once only when sbd has seen that no tool call runs.
        b.service.entries[sessionId]?.callsConfirmed = true
      }
      try body(b, child)
    }
  }

  @Test func aTickAfterARefusedPauseLeavesClaudeRunning() throws {
    try withRunningClaude { b, child in
      try refuseSessionSaves(b.home)
      let answer = b.service.handleOnLargeStack(Request(op: "pause", args: ["session": .string(sessionId)]))
      try #require(isRefusedSave(answer), "\(answer)")

      try b.tick()

      #expect(b.current()?.pause == nil)
      let events = try b.events(sessionId, ["paused", "stopped"]).map(\.kind)
      #expect(events.isEmpty, "\(events)")
      #expect(child.isRunning)
    }
  }

  /// Shows that the harness of the refused pause lets a pause stop claude.
  @Test func aSavedPauseStopsClaude() throws {
    try withRunningClaude { b, child in
      let answer = b.service.handleOnLargeStack(Request(op: "pause", args: ["session": .string(sessionId)]))

      #expect(answer.ok, "\(answer)")
      let stops = try b.events(sessionId, ["stopped"]).count
      #expect(stops == 1)
      #expect(waitUntil(seconds: 10) { !child.isRunning })
    }
  }
}

/// A request that adds a session.
enum RefusedCreation: String, CaseIterable, Sendable {
  case new
  case followup = "followup-add"
  case docket = "docket-start"
  case imported = "import"

  fileprivate func args(_ b: SaveBench) -> JSON {
    switch self {
    case .new: ["path": .string(b.folder), "name": "fresh"]
    case .followup: ["prompt": "Tidy up"]
    case .docket: ["pr": "o/r#1"]
    case .imported: ["refs": [.string(importable)]]
    }
  }
}

@Suite struct RefusedCreationTests {
  @Test(arguments: RefusedCreation.allCases)
  func aRefusedFirstSaveLeavesNoSession(_ creation: RefusedCreation) throws {
    let b = try SaveBench()
    try refuseSessionSaves(b.home)

    let answer = b.service.handleOnLargeStack(Request(op: creation.rawValue, args: creation.args(b)))

    #expect(isRefusedSave(answer), "\(answer)")
    let ids = b.service.queue.sync { Array(b.service.entries.keys) }
    #expect(ids.isEmpty, "\(ids)")
    let events = try b.service.queue.sync { try b.service.store.events() }.map(\.kind)
    #expect(events.isEmpty, "\(events)")
  }
}

// MARK: The tick

/// What the session's claude does when the wait comes due.
enum WaitRecipient: String, CaseIterable, Sendable {
  case paused
  case starting
  case stopped
  /// The launch saves the config's launch settings first.
  case stoppedWithoutLaunchSettings
  /// The launch saves `started` after claude's pane starts.
  case neverStarted
}

@Suite struct RefusedTickSaveTests {
  @Test(arguments: WaitRecipient.allCases)
  func aDueResumeWaitSendsItsMessageOnce(_ recipient: WaitRecipient) throws {
    let b = try SaveBench()
    var s = b.work()
    s.waits = [dueWait(.resume)]
    switch recipient {
    case .paused: s.pause = Pause(by: .you, since: 1)
    case .stoppedWithoutLaunchSettings: s.launchSettings = nil
    case .neverStarted: s.started = false
    case .starting, .stopped: break
    }
    try b.add(s)
    if recipient == .starting {
      b.service.queue.sync { b.service.mac.snapshot.panes[b.service.paneName(sessionId, .claude)] = live(4242) }
    }
    try refuseSessionSaves(b.home)

    for _ in 0..<3 { try b.tick() }

    // The message goes out as a launch's prompt or waits in the queue.
    let queued = b.service.queue.sync { b.service.entries[sessionId]?.pending.count ?? 0 }
    let launched = try b.launches()
    #expect(launched + queued == 1, "\(launched) launches and \(queued) queued messages")
    let sent = try b.events(sessionId, ["sent"]).count
    #expect(sent == 1)
    #expect(b.current()?.waits?.isEmpty == true)
  }

  @Test(arguments: [Wait.Then.notify, .caller])
  func aDueWaitThatSendsNothingStaysOpenUntilItsSaveSucceeds(_ then: Wait.Then) throws {
    let b = try SaveBench()
    var s = b.work()
    s.waits = [dueWait(then)]
    try b.add(s)
    try refuseSessionSaves(b.home)

    try b.tick()

    #expect(b.current()?.waits == s.waits)
    let refused = try b.events(sessionId, ["wait-resolved"]).count
    #expect(refused == 0)

    try allowSessionSaves(b.home)
    try b.tick()

    #expect(b.current()?.waits?.isEmpty == true)
    let resolved = try b.events(sessionId, ["wait-resolved"]).count
    #expect(resolved == 1)
  }

  @Test func aDueScheduleWhoseNextRunCantBeSavedSendsNothing() throws {
    let b = try SaveBench()
    var s = b.work()
    s.schedules = [Schedule(id: "r1", prompt: "look", every: 1_800_000, next: 1, by: .you, created: 1)]
    try b.add(s)
    try refuseSessionSaves(b.home)

    try b.tick()

    #expect(b.current()?.schedules == s.schedules)
    let sent = try b.events(sessionId, ["sent"]).count
    #expect(sent == 0)
    let refused = try b.launches()
    #expect(refused == 0)

    try allowSessionSaves(b.home)
    try b.tick()

    let launched = try b.launches()
    #expect(launched == 1)
  }

  @Test func aScheduleRunThatEndedIsNoLongerRunning() throws {
    let b = try SaveBench()
    let go = "\(b.home.path)/go"
    var schedule = Schedule(
      id: "r1", prompt: "while [ ! -e '\(go)' ]; do sleep 0.05; done", every: 1_800_000, next: 1, by: .you, created: 1)
    schedule.runner = .script
    var s = b.work()
    s.schedules = [schedule]
    try b.add(s)
    defer { _ = FileManager.default.createFile(atPath: go, contents: nil) }
    b.service.queue.sync { b.service.dispatchRun(sessionId, schedule, now: nowMs()) }
    try #require(b.current()?.schedule("r1")?.running != nil)
    try refuseSessionSaves(b.home)

    try #require(FileManager.default.createFile(atPath: go, contents: nil))

    try #require(waitUntil(seconds: 30) { b.service.queue.sync { b.service.runsInFlight.isEmpty } })
    let ended = b.current()?.schedule("r1")
    #expect(ended?.running == nil)
    #expect(ended?.last?.outcome == .ran, "\(String(describing: ended?.last))")
  }

  @Test func leavingDoneClearsDoneSinceSoALaterDoneStartsANewAge() throws {
    let b = try SaveBench()
    var s = b.work()
    s.doneSince = 1
    try b.add(s)
    try refuseSessionSaves(b.home)

    try b.tick()

    #expect(b.current()?.doneSince == nil)

    try allowSessionSaves(b.home)
    let answer = b.service.handleOnLargeStack(Request(op: "done", args: ["session": .string(sessionId)]))

    try #require(answer.ok, "\(answer)")
    let since = try #require(b.current()?.doneSince)
    #expect(since >= b.service.startedAt)
  }

  @Test func aHighlightThatTheStoreCantClearOnDoneStaysUntilASaveSucceeds() throws {
    let b = try SaveBench()
    var s = b.work()
    s.done = true
    s.highlighted = true
    try b.add(s)
    try refuseSessionSaves(b.home)

    b.service.queue.sync { _ = b.service.record(sessionId, "note", [:]) }

    #expect(b.current()?.highlighted == true)
    let refused = try b.events(sessionId, ["unhighlighted"]).count
    #expect(refused == 0)

    try allowSessionSaves(b.home)
    b.service.queue.sync { _ = b.service.record(sessionId, "note", [:]) }

    #expect(b.current()?.highlighted == nil)
  }

  @Test func aReclaimChangeThatTheStoreRefusesLeavesTheRecordAsItWas() throws {
    let b = try SaveBench()
    var s = b.work()
    s.reclaim = Box(Reclaim(state: .reclaiming, at: 1, repository: "acme/widgets", paths: ["build/"]))
    try b.add(s)
    try refuseSessionSaves(b.home)

    #expect(throws: (any Error).self) {
      try b.service.queue.sync { try b.service.updateReclaim(sessionId) { $0?.launch = .resume } }
    }

    #expect(b.current() == s)
  }

  /// What ended in a reclaimed session's folder, and the state that the session's reclaim then has.
  enum ReclaimEnd: String, CaseIterable, Sendable {
    case moved, movedNothing, restored, restoreFailed

    var before: Reclaim.State { [.moved, .movedNothing].contains(self) ? .reclaiming : .restoring }
    var after: Reclaim.State? {
      switch self {
      case .moved: .reclaimed
      case .restoreFailed: .failed
      case .movedNothing, .restored: nil
      }
    }
  }

  /// A reclaim that stayed `reclaiming` or `restoring` would refuse every restore until sbd restarts.
  @Test(arguments: ReclaimEnd.allCases)
  func aReclaimOrRestoreThatEndedIsNoLongerUnderWay(_ end: ReclaimEnd) throws {
    let b = try SaveBench()
    var s = b.work()
    s.reclaim = Box(Reclaim(state: end.before, at: 1, repository: "acme/widgets", paths: ["build"]))
    try b.add(s)
    let built = "\(b.folder)/build"
    try FileManager.default.createDirectory(atPath: built, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: b.home.trash, withIntermediateDirectories: true)
    try refuseSessionSaves(b.home)

    switch end {
    case .moved: _ = b.service.moveReclaimed(sessionId, cwd: b.folder, paths: ["build"])
    case .movedNothing: _ = b.service.moveReclaimed(sessionId, cwd: b.folder, paths: [])
    case .restored: b.service.queue.sync { b.service.completeRestore(sessionId) }
    case .restoreFailed: b.service.queue.sync { b.service.failRestore(sessionId, "exited with status 1") }
    }
    b.service.trashQueue.sync {}

    #expect(b.current()?.reclaim?.state == end.after)
    #expect(FileManager.default.fileExists(atPath: built) == (end != .moved))
  }
}

// MARK: Actions

@Suite struct RefusedActionSaveTests {
  /// A service whose operator holds the wait.
  private func bench(_ wait: Wait) throws -> SaveBench {
    let b = try SaveBench()
    var op = session(operatorId, .operator)
    op.cwd = b.folder
    op.claudeConfigDir = b.account
    op.waits = [wait]
    try b.add(op)
    return b
  }

  @Test func anActionThatCantBeSavedAsRunningDoesNotRun() throws {
    let wait = dueAction(.report)
    let b = try bench(wait)
    try refuseSessionSaves(b.home)

    try b.tick()
    b.service.followThroughQueue.sync {}

    #expect(b.current(operatorId)?.waits == [wait])
    let refused = try b.events(operatorId, [OperatorReport.event]).count
    #expect(refused == 0)

    try allowSessionSaves(b.home)
    try b.tick()
    b.service.followThroughQueue.sync {}

    let reports = try b.events(operatorId, [OperatorReport.event]).count
    #expect(reports == 1)
  }

  /// A report and a removal of a session that is gone finish as done. A merge that names no session
  /// ends as a question to the operator, and sbd holds it because it can't save the question.
  @Test(arguments: [
    dueAction(.report), dueAction(.rm, subject: ghost), dueAction(.rmWorktree, subject: ghost), dueAction(.merge),
  ])
  func aFinishedActionIsNoLongerRunning(_ wait: Wait) throws {
    var running = wait
    running.actionStatus = ActionStatus(kind: .running, since: 1)
    let b = try bench(running)
    try refuseSessionSaves(b.home)

    b.service.queue.sync { b.service.resumeActions() }
    b.service.followThroughQueue.sync {}

    let left = b.service.queue.sync { b.service.storedWait(operatorId, wait.id) }
    if wait.action?.kind == .merge {
      #expect(left?.actionStatus?.kind == .held)
    } else {
      #expect(left == nil)
      let resolved = try b.events(operatorId, ["wait-resolved"]).count
      #expect(resolved == 1)
    }
  }

  /// A failure that a tick saw goes from the wait once the wait no longer qualifies.
  @Test func aForgottenCIFailureStaysForgotten() throws {
    var wait = dueAction(.merge)
    wait.ciCheck = CICheck(head: "abc1234", since: 1, step: .seen)
    let b = try bench(wait)
    try refuseSessionSaves(b.home)

    b.service.queue.sync { b.service.checkFailedCI(now: nowMs()) }

    let left = try #require(b.current(operatorId)?.waits?.first)
    #expect(left.ciCheck == nil)
  }
}

// MARK: What already happened

@Suite struct RefusedRecordSaveTests {
  private func showShell(_ b: SaveBench, dead: Bool) {
    b.service.queue.sync {
      b.service.mac.snapshot.panes[b.service.paneName(sessionId, .claude)] = live(4242)
      b.service.mac.snapshot.panes[b.service.paneName(sessionId, .shell)] = PaneRow(pid: 4243, dead: dead, clients: 0)
      b.service.mac.snapshot.taken = .max
    }
  }

  private func hasShell(_ b: SaveBench) -> Bool {
    b.service.queue.sync { b.service.paneRow(sessionId, .shell) != nil }
  }

  @Test func aSessionWhoseShellExitedStillOpens() throws {
    let b = try SaveBench()
    try b.add(b.work())
    showShell(b, dead: true)
    try refuseSessionSaves(b.home)

    let answer = b.service.handleOnLargeStack(Request(op: "terminals", args: ["session": .string(sessionId)]))

    #expect(answer.ok, "\(answer)")
    #expect(b.current()?.shellClosed == true)
    #expect(!hasShell(b))
  }

  @Test func aRefusedCloseLeavesALiveShellOpen() throws {
    let b = try SaveBench()
    try b.add(b.work())
    showShell(b, dead: false)
    try refuseSessionSaves(b.home)

    let answer = b.service.handleOnLargeStack(
      Request(op: "shell", args: ["session": .string(sessionId), "open": false]))

    #expect(isRefusedSave(answer), "\(answer)")
    #expect(b.current()?.shellClosed != true)
    #expect(hasShell(b))
  }

  @Test func aCodeModeRefusalTurnsCodeModeOnAndRetries() throws {
    let b = try SaveBench()
    try b.add(b.work())
    try refuseSessionSaves(b.home)

    try b.service.queue.sync {
      _ = b.service.record(sessionId, "resumed", ["trigger": .string(LaunchTrigger.send.rawValue)])
      let launch = try #require(b.service.entries[sessionId]?.facts.lastLaunch)
      b.service.recordCodeModeRefusal(sessionId, .off, launchedAt: launch)
    }

    #expect(b.current()?.codeMode == true)
    #expect(b.service.queue.sync { b.service.entries[sessionId]?.facts.codeModeRetry } == .send)
  }

  @Test func aNewConversationIsTheOneThatTheNextResumeOpens() throws {
    let b = try SaveBench()
    try b.add(b.work())
    try refuseSessionSaves(b.home)

    try sendHook(b, ["hook_event_name": "SessionStart", "session_id": "c-other", "source": "clear"])

    #expect(b.current()?.claudeSessionId == "c-other")
  }

  /// An error here would keep the digest and the notices from claude.
  @Test func aPromptWhoseConversationCantBeNamedStillGetsItsHookAnswer() throws {
    let b = try SaveBench()
    var s = b.work()
    s.manager = true
    s.name = Manager.untitled
    try b.add(s)
    try refuseSessionSaves(b.home)

    try sendHook(b, ["hook_event_name": "UserPromptSubmit", "session_id": "c-s1", "prompt": "Plan the week"])

    #expect(b.service.queue.sync { b.service.entries[sessionId]?.facts.prompts } == 1)
    #expect(b.current()?.name == Manager.untitled)
  }

  private func sendHook(_ b: SaveBench, _ payload: JSON) throws {
    let handled = try b.service.queue.sync {
      try b.service.hook(["session": .string(sessionId), "payload": payload])
    }
    _ = try #require(handled)
  }
}

// MARK: The removal job

@Suite struct RefusedRemovalSaveTests {
  private func queued(worktree: Bool) -> Removal {
    Removal(requested: 1_000, notBefore: 1_000, worktree: worktree, branch: false, remoteBranch: false, resolve: [])
  }

  /// Runs the removal job until it has nothing left to do.
  private func runJob(_ b: SaveBench) {
    b.service.queue.sync { b.service.resumeRemovals() }
    b.service.removalQueue.sync {}
  }

  /// A session in a worktree that passes the job's checks, because a remote branch holds its commit.
  private func addWorktreeSession(_ b: SaveBench) throws -> Session {
    let git = gitShell(
      """
      git init -q -b main repo && cd repo && echo x > notes.txt && git add . && git commit -q -m one \
        && git update-ref refs/remotes/origin/main HEAD && git worktree add -q -b topic ../trees/topic
      """, in: b.folder)
    try git.run()
    git.waitUntilExit()
    try #require(git.terminationStatus == 0)
    var s = b.work()
    s.repo = "\(b.folder)/repo"
    s.cwd = "\(b.folder)/trees/topic"
    s.branch = "topic"
    s.removal = queued(worktree: true)
    try b.add(s)
    return s
  }

  @Test func aRemovalThatCantBeSavedAsRunningDeletesNothingAndFails() throws {
    let b = try SaveBench()
    var s = b.work()
    s.removal = queued(worktree: false)
    try b.add(s)
    try refuseSessionSaves(b.home)

    runJob(b)

    let removal = try #require(b.current()?.removal, "the job forgot the session")
    #expect(removal.state == .failed)
    #expect(removal.error?.contains(refusedSave) == true, "\(removal)")
    let stored = try b.service.queue.sync { try b.service.store.sessions() }
    #expect(stored == [s])
  }

  /// git no longer lists the worktree, so Keep must not take the folder in the trash for a worktree.
  @Test func aReleasedWorktreeStaysReleasedAndTheRemovalFails() throws {
    let b = try SaveBench()
    let s = try addWorktreeSession(b)
    try refuseSessionSaves(b.home, when: "json_extract(NEW.json, '$.removal.released') = 1")

    runJob(b)

    let removal = try #require(b.current()?.removal)
    #expect(removal.released, "\(removal)")
    #expect(removal.state == .failed)
    let trash = try #require(removal.trash)
    #expect(FileManager.default.fileExists(atPath: "\(trash)/notes.txt"))
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
  }

  /// A trash path that stayed would let Keep and the purge take what is at that path for the worktree's folder.
  @Test func aFailedMoveClearsTheTrashPathAndTheRemovalFails() throws {
    let b = try SaveBench()
    let s = try addWorktreeSession(b)
    let parent = (s.cwd as NSString).deletingLastPathComponent
    // A rename needs write access to the folder that holds the worktree.
    try #require(chmod(parent, 0o555) == 0)
    defer { chmod(parent, 0o755) }
    try refuseSessionSaves(
      b.home,
      when: "json_extract(NEW.json, '$.removal.trash') IS NULL AND EXISTS (SELECT 1 FROM sessions "
        + "WHERE id = NEW.id AND json_extract(json, '$.removal.trash') IS NOT NULL)")

    runJob(b)

    let removal = try #require(b.current()?.removal)
    #expect(removal.trash == nil, "\(removal)")
    #expect(removal.state == .failed)
    // The store still holds the path, which shows that it refused the save that cleared it.
    let stored = try b.service.queue.sync { try b.service.store.sessions() }.first?.removal?.trash
    #expect(stored != nil)
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/notes.txt"))
  }
}
