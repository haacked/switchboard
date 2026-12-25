import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// Which processes belong to a session whose panes sbd recorded a moment before it read `table`.
@Suite struct PaneStopTests {
  private static let claude = 100
  private static let job = 110
  private static let shell = 200
  private static let late = 300
  private static let started: Int64 = 1_700_000_000_000_000

  private static let recorded = PaneStop(
    processes: [claude: started, job: started, shell: started], spared: [claude, shell], inClaudePane: [claude, job])

  private func table(_ late: ProcessRow..., claudeStarted: Int64 = started) -> ProcessTable {
    ProcessTable(
      nativeRows: [
        row(Self.claude, ppid: 50, startTime: claudeStarted), row(Self.job, ppid: 1, startTime: Self.started),
        row(Self.shell, ppid: 50, startTime: Self.started),
      ] + late)
  }

  private func row(_ pid: Int, ppid: Int, startTime: Int64 = started + 1, isZombie: Bool = false) -> ProcessRow {
    ProcessRow(pid: pid, ppid: ppid, pgid: pid, startTime: startTime, isZombie: isZombie, tty: 0x1000005)
  }

  private let holder = [FolderUser(pid: late, use: .workingFolder, path: "/w")]

  /// `classify` calls a process with a terminal foreign, also when it doesn't use the folder. A job that claude starts
  /// after sbd recorded the panes has claude's terminal, so `ownPids` must claim it.
  @Test func classifyCallsALateProcessBelowARecordedJobForeignButItBelongsToTheSession() {
    let table = table(row(Self.late, ppid: Self.job))

    #expect(classifiedReason(table, users: []) == .terminal)
    #expect(Self.recorded.ownPids(in: table).contains(Self.late))
  }

  @Test func classifyCallsALateChildOfClaudeInTheFolderForeignButItBelongsToTheSession() {
    let table = table(row(Self.late, ppid: Self.claude))

    #expect(classifiedReason(table, users: holder) == .startedDuringRead)
    #expect(Self.recorded.ownPids(in: table).contains(Self.late))
    #expect(Self.recorded.foreign(holder, sorted: [:], in: table).isEmpty)
  }

  /// The reason that `classify` gives the late process, which started after the first of its two reads.
  private func classifiedReason(_ table: ProcessTable, users: [FolderUser]) -> SessionProcesses.Reason? {
    SessionProcesses.classify(
      users: users, before: self.table(), table: table, recorded: Self.recorded.processes, sessionId: "swb_a",
      startedSince: 0, sparing: Self.recorded.spared, environment: { _ in .hidden }, argv: { _ in [] }
    ).foreign.first { $0.pid == Self.late }?.reason
  }

  /// The job's own parent exited. sbd recorded the job while it ran below claude.
  @Test(arguments: [claude, job])
  func aLateProcessFurtherBelowClaudeBelongsToTheSession(_ root: Int) {
    let table = table(row(301, ppid: root), row(Self.late, ppid: 301))

    #expect(Self.recorded.ownPids(in: table).isSuperset(of: [301, Self.late]))
    #expect(Self.recorded.foreign(holder, sorted: [:], in: table).isEmpty)
  }

  /// The user can start a command after sbd saw an idle shell. A detached process has the parent 1.
  @Test(arguments: [shell, 50, 1])
  func aLateProcessThatIsNotBelowClaudeIsForeign(_ parent: Int) {
    let table = table(row(Self.late, ppid: parent))

    #expect(!Self.recorded.ownPids(in: table).contains(Self.late))
    #expect(Self.recorded.foreign(holder, sorted: [:], in: table) == holder)
  }

  @Test func aChildOfAProcessThatReusedClaudesPidIsForeign() {
    let table = table(row(Self.late, ppid: Self.claude), claudeStarted: Self.started + 1)

    #expect(Self.recorded.ownPids(in: table).isDisjoint(with: [Self.claude, Self.late]))
    #expect(Self.recorded.foreign(holder, sorted: [:], in: table) == holder)
  }

  @Test func aProcessThatReusedARecordedPidIsForeign() {
    let stop = PaneStop(processes: [Self.late: Self.started], inClaudePane: [Self.late])

    #expect(stop.foreign(holder, sorted: [:], in: table(row(Self.late, ppid: 1))) == holder)
  }

  /// sbd stores 0 for a start time that it couldn't read.
  @Test func aProcessBelowAClaudeWithoutAStartTimeIsForeign() {
    let stop = PaneStop(processes: [Self.claude: 0], inClaudePane: [Self.claude])
    let table = table(row(Self.late, ppid: Self.claude), claudeStarted: 0)

    #expect(stop.ownPids(in: table).isEmpty)
    #expect(stop.foreign(holder, sorted: [:], in: table) == holder)
  }

  @Test func aHolderThatExitedHoldsNothing() {
    #expect(Self.recorded.foreign(holder, sorted: [:], in: table()).isEmpty)
    #expect(Self.recorded.foreign(holder, sorted: [:], in: table(row(Self.late, ppid: 50, isZombie: true))).isEmpty)
  }

  @Test func everyHolderIsForeignWhenTheTableCouldNotBeRead() {
    #expect(Self.recorded.foreign(holder, sorted: [:], in: ProcessTable()) == holder)
  }

  /// A job whose parent exited before the record runs below no pane. Only its environment names the session.
  @Test func aLateChildOfAnOwnProcessOutsideThePanesIsNotForeign() {
    let table = table(row(400, ppid: 1), row(Self.late, ppid: 400))

    #expect(Self.recorded.foreign(holder, sorted: [400: Self.started + 1], in: table).isEmpty)
  }

  @Test func aProcessThatReusedAnOwnPidIsForeign() {
    let table = table(row(Self.late, ppid: 1))

    #expect(Self.recorded.foreign(holder, sorted: [Self.late: Self.started], in: table) == holder)
  }

  @Test func aLateChildOfTheShellIsForeignBesideAnOwnProcess() {
    let table = table(row(400, ppid: 1), row(Self.late, ppid: Self.shell))

    #expect(Self.recorded.foreign(holder, sorted: [400: Self.started + 1], in: table) == holder)
  }

  /// tmux 3.8 prints no pid for a moment while a pane's program exits. Every process on the machine runs below pid 0, so
  /// the pids below it are not what the shell runs. sbd looks again after a `GitUnanswered`.
  @Test(arguments: [0, 1, -1])
  func aShellPaneWithoutAUsablePidIsNoRunningCommand(pid: Int) throws {
    try withService { service, _ in
      let s = session("s1", .work)
      service.queue.sync {
        service.entries["s1"] = Service.Entry(session: s)
        service.mac.snapshot.panes[service.paneName("s1", .shell)] = PaneRow(pid: pid, dead: false, clients: 0)

        #expect(throws: GitUnanswered.self) { try service.requireIdleShell(s) }
        #expect(service.livePanePids("s1").isEmpty)
      }
    }
  }
}
