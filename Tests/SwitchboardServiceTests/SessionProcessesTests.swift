import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// `SessionProcesses.classify` decides which processes a worktree delete sends SIGTERM and SIGKILL. Each test below
/// starts from a process that meets every condition of one rule and breaks exactly one of them. The environment and
/// argv come from injected closures, because this Mac hides the environment of platform binaries and a CI runner
/// does not.
@Suite struct SessionProcessesTests {
  private static let created: Int64 = 1_700_000_000_000
  private static let createdMicroseconds = created * 1000
  private static let after = createdMicroseconds + 5_000_000
  private static let sessionId = "swb_k92d2"
  private static let pid = 4242
  private static let folder = "/Users/x/dev/worktrees/repo/branch"
  private static let noTerminal = ProcessRow.noTerminal
  private static let aTerminal: Int32 = 0x1000005

  private static let marked = ProcessTable.Environment.readable(["PATH=/bin", "SB_SESSION_ID=\(sessionId)"])
  private static let hidden = ProcessTable.Environment.hidden
  private static let args = ["/usr/bin/nc", "-lkU", "../probe.sock"]

  private func user(_ pid: Int = Self.pid, _ use: FolderUse = .workingFolder) -> FolderUser {
    FolderUser(pid: pid, use: use, path: Self.folder)
  }

  private func row(
    _ pid: Int = Self.pid, ppid: Int = 1, startTime: Int64 = Self.after, isZombie: Bool = false,
    tty: Int32? = Self.noTerminal
  ) -> ProcessRow {
    ProcessRow(pid: pid, ppid: ppid, pgid: pid, startTime: startTime, isZombie: isZombie, tty: tty)
  }

  /// Classifies with each pid's environment from `environments`, or `environment` for a pid that it leaves out.
  private func classify(
    _ users: [FolderUser], _ rows: [ProcessRow], before: [ProcessRow]? = nil, recorded: [Int: Int64] = [:],
    sparing: Set<Int> = [], environments: [Int: ProcessTable.Environment] = [:],
    environment: ProcessTable.Environment = Self.marked
  ) -> (own: [Int: Int64], foreign: [SessionProcesses.ForeignProcess]) {
    classify(
      users, ProcessTable(nativeRows: rows), before: before.map { ProcessTable(nativeRows: $0) }, recorded: recorded,
      sparing: sparing, environments: environments, environment: environment)
  }

  private func classify(
    _ users: [FolderUser], _ table: ProcessTable, before: ProcessTable? = nil, recorded: [Int: Int64] = [:],
    sparing: Set<Int> = [], environments: [Int: ProcessTable.Environment] = [:],
    environment: ProcessTable.Environment = Self.marked
  ) -> (own: [Int: Int64], foreign: [SessionProcesses.ForeignProcess]) {
    let result = SessionProcesses.classify(
      users: users, before: before, table: table, recorded: recorded, sessionId: Self.sessionId,
      startedSince: Self.created,
      sparing: sparing, environment: { environments[$0] ?? environment }, argv: { _ in Self.args })
    return (result.own, result.foreign)
  }

  private func foreign(_ pid: Int, in result: (own: [Int: Int64], foreign: [SessionProcesses.ForeignProcess]))
    -> SessionProcesses.ForeignProcess?
  {
    result.foreign.first { $0.pid == pid }
  }

  // MARK: R3, a hidden environment

  /// nc and other programs that ship with macOS show their argv and hide their environment on this Mac.
  @Test(arguments: [createdMicroseconds, createdMicroseconds + 999, after])
  func anOrphanWithAHiddenEnvironmentThatWorksInTheFolderIsOwn(startTime: Int64) {
    let result = classify([user()], [row(startTime: startTime)], environment: Self.hidden)

    #expect(result.own == [Self.pid: startTime])
    #expect(result.foreign.isEmpty)
  }

  @Test(arguments: [FolderUse.program, .openFile])
  func aHiddenEnvironmentThatUsesTheFolderOnlyThroughAFileIsForeign(use: FolderUse) {
    let result = classify([user(Self.pid, use)], [row()], environment: Self.hidden)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .onlyThrough(use), "\(String(describing: reason))")
  }

  /// One microsecond before `created` rounds up to `created` when the start time is rounded to milliseconds.
  @Test func aHiddenEnvironmentThatStartedOneMicrosecondBeforeTheSessionIsForeign() {
    let result = classify([user()], [row(startTime: Self.createdMicroseconds - 1)], environment: Self.hidden)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .startedBefore, "\(String(describing: reason))")
  }

  @Test func aHiddenEnvironmentWithATerminalIsForeign() {
    let result = classify([user()], [row(tty: Self.aTerminal)], environment: Self.hidden)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .terminal, "\(String(describing: reason))")
  }

  /// A failed `KERN_PROCARGS2` read gives no argv and no environment, which is not a hidden environment.
  @Test func aProcessWhoseArgumentsCantBeReadIsForeign() {
    let result = classify([user()], [row()], environment: .unreadable)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .unreadable, "\(String(describing: reason))")
  }

  /// A daemon that retitles itself zeroes its own environment strings, so the kernel hides nothing.
  @Test func aProcessThatEmptiedItsOwnEnvironmentIsForeign() {
    let result = classify([user()], [row()], environment: .readable([]))

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .notStartedBySession, "\(String(describing: reason))")
  }

  /// A row without a terminal device counts as one with a terminal.
  @Test func aHiddenEnvironmentWithNoTerminalDeviceIsForeign() {
    let result = classify([user()], [row(tty: nil)], environment: Self.hidden)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .terminal, "\(String(describing: reason))")
  }

  @Test func aZombieWithAHiddenEnvironmentIsNotOwn() {
    let result = classify([user()], [row(isZombie: true)], environment: Self.hidden)

    #expect(result.own.isEmpty)
    #expect(result.foreign.isEmpty)
  }

  /// A table parsed from `ps` text has no start times and no terminals.
  @Test func aHiddenEnvironmentInATableParsedFromPsIsNotOwn() {
    let table = ProcessTable.parse("\(Self.pid) 1 \(Self.pid) /usr/bin/nc -lkU ../probe.sock\n")

    let result = classify([user()], table, environment: Self.hidden)

    #expect(result.own.isEmpty)
  }

  // MARK: R2, the session's marker

  @Test(arguments: [FolderUse.workingFolder, .program, .openFile])
  func anOrphanWithTheMarkerIsOwnWhateverItsUse(use: FolderUse) {
    let result = classify([user(Self.pid, use)], [row()])

    #expect(result.own == [Self.pid: Self.after])
    #expect(result.foreign.isEmpty)
  }

  @Test(arguments: [createdMicroseconds, createdMicroseconds + 999])
  func aProcessWithTheMarkerThatStartedWithinTheCreatedMillisecondIsOwn(startTime: Int64) {
    let result = classify([user()], [row(startTime: startTime)])

    #expect(result.own == [Self.pid: startTime])
  }

  @Test func aProcessWithTheMarkerThatStartedOneMicrosecondBeforeTheSessionIsForeign() {
    let result = classify([user()], [row(startTime: Self.createdMicroseconds - 1)])

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .startedBefore, "\(String(describing: reason))")
  }

  /// The child of a leftover has a live parent, which is itself the session's own.
  @Test func aProcessWithTheMarkerWhoseParentIsOwnIsOwn() {
    let leftover = 100
    let child = 101
    let rows = [row(leftover), row(child, ppid: leftover, startTime: Self.after + 1)]

    let result = classify([user(leftover), user(child)], rows)

    #expect(result.own == [leftover: Self.after, child: Self.after + 1])
    #expect(result.foreign.isEmpty)
  }

  @Test(arguments: ["swb_other", "\(sessionId)x"])
  func anOrphanWithAnotherSessionsMarkerIsForeign(other: String) {
    let result = classify([user()], [row()], environment: .readable(["PATH=/bin", "SB_SESSION_ID=\(other)"]))

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .otherSession(other), "\(String(describing: reason))")
  }

  /// `X_SB_SESSION_ID` is another variable, so the environment holds no `SB_SESSION_ID`.
  @Test(arguments: [["PATH=/bin"], ["PATH=/bin", "X_SB_SESSION_ID=\(sessionId)"]])
  func anOrphanWhoseReadableEnvironmentHoldsNoMarkerIsForeign(environment: [String]) {
    let result = classify([user()], [row()], environment: .readable(environment))

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .notStartedBySession, "\(String(describing: reason))")
  }

  @Test func aProcessWithTheMarkerAndATerminalIsForeign() {
    let result = classify([user()], [row(tty: Self.aTerminal)])

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .terminal, "\(String(describing: reason))")
  }

  @Test func aZombieWithTheMarkerIsNotOwn() {
    let result = classify([user()], [row(isZombie: true)])

    #expect(result.own.isEmpty)
    #expect(result.foreign.isEmpty)
  }

  @Test func aUserThatTheTableDoesNotListIsNotOwn() {
    let result = classify([user(Self.pid)], [row(Self.pid + 1)])

    #expect(result.own[Self.pid] == nil)
    #expect(foreign(Self.pid, in: result) == nil)
  }

  @Test func aProcessWithTheMarkerInATableParsedFromPsIsNotOwn() {
    let table = ProcessTable.parse("\(Self.pid) 1 \(Self.pid) /bin/sleep 100\n")

    let result = classify([user()], table)

    #expect(result.own.isEmpty)
  }

  // MARK: Two reads of the table

  @Test func aFolderUserWithTheSameStartTimeInBothReadsIsOwn() {
    let result = classify([user()], [row()], before: [row()], environment: Self.hidden)

    #expect(result.own == [Self.pid: Self.after])
  }

  /// A pid that the earlier read lists with another start time named another process during the folder read.
  @Test func aFolderUserWhosePidHadAnotherStartTimeInTheEarlierReadIsForeign() {
    let result = classify(
      [user()], [row()], before: [row(startTime: Self.after - 1)], environment: Self.hidden)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .startedDuringRead, "\(String(describing: reason))")
  }

  /// An empty earlier read lists no pid, so it counts as a failed read.
  @Test(arguments: [[ProcessRow](), [ProcessRow(pid: 1, ppid: 0, pgid: 1, startTime: 1)]])
  func aFolderUserThatTheEarlierReadDoesNotListIsForeign(before: [ProcessRow]) {
    let result = classify([user()], [row()], before: before, environment: Self.hidden)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .startedDuringRead, "\(String(describing: reason))")
  }

  /// R1 doesn't depend on the folder read, so a recorded process that also uses the folder stays own.
  @Test func aRecordedProcessThatStartedDuringTheReadIsStillOwn() {
    let result = classify([user()], [row()], before: [], recorded: [Self.pid: Self.after], environment: Self.hidden)

    #expect(result.own == [Self.pid: Self.after])
  }

  /// A failed read gives an empty table, so sbd can't tell whether any process still runs.
  @Test func anEmptyTableMakesEveryFolderUserAndRecordedProcessForeign() {
    let job = 300
    let result = classify([user(), user()], [], recorded: [job: Self.after], environment: Self.hidden)

    #expect(result.own.isEmpty)
    #expect(result.foreign.map(\.pid) == [job, Self.pid])
    #expect(result.foreign.allSatisfy { $0.reason == .unreadable })
    #expect(foreign(Self.pid, in: result)?.user == user())
  }

  // MARK: Reason order

  /// The facts from the process table come before the environment, so the reason is the same whether the kernel
  /// shows the environment, as on CI, or hides it, as on this Mac.
  @Test(arguments: [
    hidden, marked, .readable(["PATH=/bin"]), .readable(["SB_SESSION_ID=swb_other"]), .unreadable,
  ])
  func aProcessThatStartedBeforeTheSessionGivesThatReasonForEveryEnvironment(environment: ProcessTable.Environment) {
    let result = classify([user()], [row(startTime: Self.createdMicroseconds - 60_000_000)], environment: environment)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .startedBefore, "\(String(describing: reason))")
  }

  /// A process that started before the session has the earlier reason, even when its parent still runs.
  @Test func aProcessThatStartedBeforeTheSessionAndHasALiveParentGivesStartedBefore() {
    let parent = 777
    let early = Self.createdMicroseconds - 60_000_000
    let result = classify([user()], [row(ppid: parent, startTime: early), row(parent, startTime: early)])

    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .startedBefore, "\(String(describing: reason))")
  }

  /// A process whose arguments sbd can't read gives that reason before the way it uses the folder.
  @Test(arguments: [FolderUse.workingFolder, .program, .openFile])
  func aProcessWhoseArgumentsCantBeReadGivesUnreadableWhateverItsUse(use: FolderUse) {
    let result = classify([user(Self.pid, use)], [row()], environment: .unreadable)

    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .unreadable, "\(String(describing: reason))")
  }

  /// A user's shell, an editor, and the test runner's children have a live parent. The hidden environment is the
  /// R3 case. The session's own marker is left out, because R2 doesn't need an orphan.
  @Test(arguments: [hidden, .readable(["PATH=/bin"]), .readable(["SB_SESSION_ID=swb_other"]), .unreadable])
  func aProcessWithALiveParentIsForeignForThatParentWithEveryEnvironment(environment: ProcessTable.Environment) {
    let parent = 777
    let rows = [row(ppid: parent), row(parent, startTime: Self.createdMicroseconds - 60_000_000)]

    let result = classify([user()], rows, environment: environment)

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .liveParent(parent), "\(String(describing: reason))")
  }

  // MARK: R1, the session's tree

  /// A background job of claude or a `nohup` job of the shell pane keeps a live parent and can run outside the
  /// worktree.
  @Test func aRecordedProcessWhoseStartTimeMatchesIsOwnWithALiveParentAndNoFolderUse() {
    let job = 300
    let parent = 250
    let rows = [row(job, ppid: parent), row(parent)]

    let result = classify([], rows, recorded: [job: Self.after], environment: Self.hidden)

    #expect(result.own == [job: Self.after])
    #expect(result.foreign.isEmpty)
  }

  /// The recorded process exited and another process took its pid.
  @Test func aRecordedPidWhoseStartTimeChangedIsNeitherOwnNorForeign() {
    let job = 300
    let rows = [row(job, startTime: Self.after + 1_000_000)]

    let result = classify([], rows, recorded: [job: Self.after], environment: Self.hidden)

    #expect(result.own.isEmpty)
    #expect(result.foreign.isEmpty)
  }

  @Test func aRecordedPidThatExitedIsNeitherOwnNorForeign() {
    let result = classify([], [row(Self.pid + 1)], recorded: [Self.pid: Self.after])

    #expect(result.own.isEmpty)
    #expect(result.foreign.isEmpty)
  }

  @Test func aRecordedProcessWithATerminalIsForeign() {
    let job = 300
    let rows = [row(job, ppid: 250, tty: Self.aTerminal), row(250)]

    let result = classify([], rows, recorded: [job: Self.after], environment: Self.hidden)

    #expect(result.own.isEmpty)
    let reason = foreign(job, in: result)?.reason
    #expect(reason == .terminal, "\(String(describing: reason))")
  }

  /// The recorded processes include each pane's own process, which `sparing` holds.
  @Test func aRecordedProcessThatIsSparedIsNotOwn() {
    let pane = 250
    let rows = [row(pane, ppid: 200)]

    let result = classify([], rows, recorded: [pane: Self.after], sparing: [pane], environment: Self.hidden)

    #expect(result.own.isEmpty)
    #expect(foreign(pane, in: result)?.reason == .spared)
  }

  // MARK: Descendants

  @Test func aDescendantOfAnOwnRootWithNoFolderUseIsOwn() {
    let root = 100
    let child = 101
    let grandchild = 102
    let rows = [
      row(root), row(child, ppid: root, startTime: Self.after + 1),
      row(grandchild, ppid: child, startTime: Self.after + 2),
    ]

    let result = classify([user(root)], rows, environment: Self.hidden)

    #expect(result.own == [root: Self.after, child: Self.after + 1, grandchild: Self.after + 2])
    #expect(result.foreign.isEmpty)
  }

  /// A descendant that also uses the folder has its own reason, a live parent, and still belongs to the root.
  @Test func aDescendantOfAnOwnRootThatWorksInTheFolderIsOwnAndNotForeign() {
    let root = 100
    let child = 101
    let rows = [row(root), row(child, ppid: root, startTime: Self.after + 1)]

    let result = classify([user(root), user(child)], rows, environment: Self.hidden)

    #expect(result.own == [root: Self.after, child: Self.after + 1])
    #expect(result.foreign.isEmpty)
  }

  @Test func aSparedDescendantOfAnOwnRootIsNotOwn() {
    let root = 100
    let child = 101
    let rows = [row(root), row(child, ppid: root)]

    let result = classify([user(root)], rows, sparing: [child], environment: Self.hidden)

    #expect(result.own[child] == nil)
  }

  /// A tmux or screen server, or an interactive shell, that a session started has a terminal somewhere below it.
  /// The terminal can sit on a child or a grandchild.
  @Test(arguments: [1, 2])
  func aRootWhoseDescendantHasATerminalMovesWithItsSubtreeToForeign(depth: Int) {
    let root = 100
    var rows = [row(root)]
    for level in 1...depth {
      rows.append(row(root + level, ppid: root + level - 1, tty: level == depth ? Self.aTerminal : Self.noTerminal))
    }

    let result = classify([user(root)], rows, environment: Self.hidden)

    #expect(result.own.isEmpty)
    for pid in rows.map(\.pid) {
      let reason = foreign(pid, in: result)?.reason
      #expect(reason == .terminal, "\(pid): \(String(describing: reason))")
    }
  }

  @Test func aRecordedRootWhoseDescendantHasATerminalIsForeign() {
    let job = 300
    let child = 301
    let rows = [row(job, ppid: 250), row(250), row(child, ppid: job, tty: Self.aTerminal)]

    let result = classify([], rows, recorded: [job: Self.after], environment: Self.hidden)

    #expect(result.own.isEmpty)
    let reason = foreign(job, in: result)?.reason
    #expect(reason == .terminal, "\(String(describing: reason))")
  }

  // MARK: Spared

  /// A pane's process, its ancestors, and sbd's tmux servers. A server that inherited a session's id would
  /// otherwise be the session's own.
  @Test func aPaneAncestryPidIsForeignAsSpared() {
    let result = classify([user()], [row()], sparing: [Self.pid])

    #expect(result.own.isEmpty)
    let reason = foreign(Self.pid, in: result)?.reason
    #expect(reason == .spared, "\(String(describing: reason))")
    #expect("\(String(describing: reason))".contains("a Switchboard pane or tmux server"))
  }

  /// The caller's ancestry outranks the pane ancestry, so the reason names the request.
  @Test func aPidInTheCallersAncestryIsForeignAsTheSender() {
    let result = SessionProcesses.classify(
      users: [user()], table: ProcessTable(nativeRows: [row()]), recorded: [:], sessionId: Self.sessionId,
      startedSince: Self.created, sparing: [Self.pid], caller: [Self.pid], environment: { _ in Self.marked },
      argv: { _ in Self.args })

    #expect(result.own.isEmpty)
    let reason = result.foreign.first { $0.pid == Self.pid }?.reason
    #expect(reason == .sentThisRequest)
    #expect("\(String(describing: reason))".contains("sent this request"))
  }

  // MARK: Mixed

  @Test func noUsersAndNoRecordedProcessesGiveNothing() {
    let result = classify([], [row()])

    #expect(result.own.isEmpty)
    #expect(result.foreign.isEmpty)
  }

  @Test func oneOwnAndOneForeignProcessGiveBothLists() {
    let own = 100
    let other = 200
    let rows = [row(own), row(other)]

    let result = classify(
      [user(own), user(other)], rows, environments: [other: .readable(["SB_SESSION_ID=swb_other"])])

    #expect(result.own == [own: Self.after])
    #expect(result.foreign.map(\.pid) == [other])
  }

  // MARK: Refusal text

  private static let mention = "fix-flags (\(sessionId))"
  private static let again = "run `sb rm --worktree` again"

  private func refusal(_ foreign: [SessionProcesses.ForeignProcess], commands: [Int: String]) -> String {
    let ps = commands.sorted { $0.key < $1.key }.map { "\($0.key) 1 \($0.key) \($0.value)" }.joined(separator: "\n")
    return SessionProcesses.refusal(
      foreign, in: ProcessTable.parse(ps + "\n"), cwd: Self.folder, mention: Self.mention, again: Self.again)
  }

  @Test func theRefusalNamesEachProcessWithItsCommandUseAndReason() {
    let cwd = SessionProcesses.ForeignProcess(pid: 100, user: user(100), reason: .startedBefore)
    let program = SessionProcesses.ForeignProcess(pid: 101, user: user(101, .program), reason: .notStartedBySession)

    let text = refusal([cwd, program], commands: [100: "/bin/sleep 100", 101: "/usr/bin/nc -lkU s.sock"])

    #expect(text.contains("100 (/bin/sleep 100, cwd \(Self.folder), \(cwd.reason))"), Comment(rawValue: text))
    #expect(
      text.contains("101 (/usr/bin/nc -lkU s.sock, program \(Self.folder), \(program.reason))"), Comment(rawValue: text)
    )
  }

  @Test func theRefusalLeavesOutTheUseOfARecordedProcessThatDoesNotUseTheFolder() {
    let job = SessionProcesses.ForeignProcess(pid: 300, user: nil, reason: .terminal)

    let text = refusal([job], commands: [300: "/bin/sleep 100"])

    #expect(text.contains("300 (/bin/sleep 100, \(job.reason))"), Comment(rawValue: text))
  }

  @Test func theRefusalSaysWhatSbdDidAndHowToTryAgain() {
    let text = refusal(
      [SessionProcesses.ForeignProcess(pid: 100, user: user(100), reason: .startedBefore)],
      commands: [100: "/bin/sleep 100"])

    #expect(
      text.hasPrefix("Processes in \(Self.folder) that aren't \(Self.mention)'s own still run: "),
      Comment(rawValue: text))
    #expect(text.hasSuffix("sbd sent them no signal. Stop them, then \(Self.again)."), Comment(rawValue: text))
  }

  @Test func theErrorAfterTheStopNamesWhatStillRunsAndHowToTryAgain() {
    let survivors = SessionProcesses(
      own: [300: 1], foreign: [.init(pid: 100, user: user(100), reason: .startedBefore)])
    let table = ProcessTable.parse("300 1 300 /bin/sleep 300\n100 1 100 /bin/sleep 100\n")

    let text = survivors.failedStop(in: table, mention: Self.mention, again: Self.again)

    #expect(
      text.hasPrefix("\(Self.mention)'s processes still run after SIGTERM and SIGKILL: "), Comment(rawValue: text))
    #expect(text.contains("300 (/bin/sleep 300)"), Comment(rawValue: text))
    #expect(
      text.contains("100 (/bin/sleep 100, cwd \(Self.folder), started before the session)"), Comment(rawValue: text))
    #expect(text.hasSuffix(". Run `sb rm --worktree` again."), Comment(rawValue: text))
  }

  @Test func theRefusalNamesTheFirstFiveProcessesAndCountsTheRest() {
    let pids = Array(100..<107)
    let foreign = pids.map { SessionProcesses.ForeignProcess(pid: $0, user: user($0), reason: .startedBefore) }

    let text = refusal(foreign, commands: Dictionary(uniqueKeysWithValues: pids.map { ($0, "/bin/sleep \($0)") }))

    for pid in pids.prefix(5) { #expect(text.contains("\(pid) (/bin/sleep \(pid), "), Comment(rawValue: text)) }
    for pid in pids.dropFirst(5) { #expect(!text.contains("\(pid) (/bin/sleep"), Comment(rawValue: text)) }
    #expect(text.contains("and 2 more"), Comment(rawValue: text))
  }

  @Test func theRefusalOfFiveProcessesCountsNoRest() {
    let pids = Array(100..<105)
    let foreign = pids.map { SessionProcesses.ForeignProcess(pid: $0, user: user($0), reason: .startedBefore) }

    let text = refusal(foreign, commands: Dictionary(uniqueKeysWithValues: pids.map { ($0, "/bin/sleep \($0)") }))

    #expect(!text.contains(try! Regex("and \\d+ more")), Comment(rawValue: text))
  }

  // MARK: ssh master

  /// A master that ControlPersist keeps carries other connections to its host, so sbd never ends it.
  @Test func anSSHMasterBelowAnOwnRootIsForeign() {
    let root = 100
    let master = 101
    let rows = [row(root), row(master, ppid: root)]

    let result = SessionProcesses.classify(
      users: [user(root)], table: ProcessTable(nativeRows: rows), recorded: [:], sessionId: Self.sessionId,
      startedSince: Self.created, environment: { _ in Self.hidden },
      argv: { $0 == master ? ["ssh: /Users/x/.ssh/cm-mini [mux]"] : Self.args })

    #expect(result.own[master] == nil)
    #expect(result.foreign.first { $0.pid == master }?.reason == .sshMaster)
  }

  /// sbd couldn't read the recorded process's start time, so it can't show that the pid still names that process.
  @Test func aRecordedProcessWithNoStartTimeIsForeign() {
    let job = 300
    let rows = [row(job, ppid: 250), row(250)]

    let result = classify([], rows, recorded: [job: 0], environment: Self.hidden)

    #expect(result.own.isEmpty)
    #expect(foreign(job, in: result)?.reason == .unreadable)
  }

  // MARK: R2 with a live parent

  /// The session's id ties the process to the session, so a live parent does not keep it. ppid 0 is the parent of
  /// launchd itself.
  @Test(arguments: [0, 2, 501, 98_765])
  func aProcessWithTheSessionsIdIsALeftoverWhateverItsParent(ppid: Int) {
    let result = classify([user()], [row(ppid: ppid)])

    #expect(result.own == [Self.pid: Self.after])
  }

  // MARK: Pane ancestry

  /// The server 500 is not an ancestor of the pane's process, so only the server's own entry spares it.
  @Test func paneAncestryHoldsEachPanesProcessItsAncestorsAndItsServer() throws {
    try withService { service, _ in
      let spared = service.queue.sync {
        service.mac.snapshot.panes["a-claude"] = PaneRow(pid: 300, dead: false, clients: 0, server: 500)
        service.mac.snapshot.processes = ProcessTable(nativeRows: [
          ProcessRow(pid: 300, ppid: 250, pgid: 300), ProcessRow(pid: 250, ppid: 1, pgid: 250),
          ProcessRow(pid: 500, ppid: 1, pgid: 500), ProcessRow(pid: 400, ppid: 1, pgid: 400),
        ])
        return service.paneAncestry()
      }

      #expect(spared.isSuperset(of: [300, 250, 500, Int(getpid())]))
      #expect(!spared.contains(400))
    }
  }
}
