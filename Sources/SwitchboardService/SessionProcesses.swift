import Foundation
import SwitchboardCore

/// The processes that still run below a session's panes or in its folder after the panes close, sorted into the
/// ones that sbd may stop and the rest. sbd stops the first before it deletes the folder. It sends no signal while any
/// other process remains, because the user may want to keep that process.
struct SessionProcesses {
  /// Why a process is not the session's own.
  enum Reason: Equatable, Sendable, CustomStringConvertible {
    case sentThisRequest
    case spared
    case terminal
    case sshMaster
    case otherSession(String)
    case startedBefore
    case notStartedBySession
    case unreadable
    case onlyThrough(FolderUse)
    case liveParent(Int)
    case startedDuringRead
    case connected
    case app
    case unreadableFiles

    var description: String {
      switch self {
      case .sentThisRequest: "it sent this request"
      case .spared: "a Switchboard pane or tmux server"
      case .terminal: "it or a process below it uses a terminal"
      case .sshMaster: "it or a process below it is an ssh master that other connections share"
      case .otherSession(let id): "it or a process below it was started by \(id)"
      case .startedBefore: "started before the session"
      case .notStartedBySession: "not started by the session"
      case .unreadable: "sbd can't read its arguments or its start time"
      case .onlyThrough(let use): "uses the folder only as its \(use.rawValue)"
      case .liveParent(let pid): "its parent \(pid) still runs"
      case .startedDuringRead: "it started while sbd read the folder"
      case .connected: "it is connected to a process that has a terminal or that sbd can't find"
      case .app: "it or a process below it is an app that can show windows"
      case .unreadableFiles: "sbd can't read the open files or the terminal of it or a process below it"
      }
    }
  }

  /// A process that is not the session's own, and how it uses the folder when it does.
  struct ForeignProcess: Equatable, Sendable {
    var pid: Int
    var user: FolderUser?
    var reason: Reason
  }

  /// The start time of each of the session's own processes, in microseconds since the epoch. With `orphans`, it also
  /// holds the processes of the trees that `OrphanTrees` finds stoppable, whoever started them.
  var own: [Int: Int64] = [:]
  /// Every other process, in pid order.
  var foreign: [ForeignProcess] = []

  var isEmpty: Bool { own.isEmpty && foreign.isEmpty }

  /// Sorts the processes in `recorded` and `users`. `recorded` holds the processes that `beginPaneStop` found below
  /// the session's panes, with their start times. `users` are the processes that use the session's folder, as
  /// `Processes.using` defines it. `since` is the session's `created`, in milliseconds since the epoch. `before` is
  /// a table that sbd read before `users`, and `table` is one that it read after them.
  ///
  /// A process is the session's own when one of these rules holds for it, and so is every process below it:
  /// - R1: `recorded` holds it with the start time that the table holds now.
  /// - R2: it uses the folder, it started at or after `since`, and its environment holds the exact entry
  ///   `SB_SESSION_ID=<sessionId>`. The Bash tool runs each command in a new POSIX session, so the environment is the
  ///   only link between the session and a watcher that a Bash command starts.
  /// - R3: its working folder is in the folder, its parent is pid 1, it started at or after `since`, sbd can read
  ///   its arguments, and the kernel leaves out its environment, as `ProcessTable.Environment.hidden` describes.
  ///   Then nothing in the process names the session that started it, and no live process waits on it.
  ///
  /// These are never the session's own: a pid in `sparing` or `caller`, an ssh master that ControlPersist keeps,
  /// and every process of a tree whose root or any process below it has a controlling terminal, as an interactive
  /// shell or a tmux server does. A row without a terminal device counts as one with a terminal. A table parsed
  /// from `ps` holds start time 0 and no terminal device, so it gives no own process. A zombie, a pid that the table
  /// does not list, and a recorded pid whose start time changed have exited. A folder user that `before` does not
  /// list with the start time that `table` holds is never the session's own either, because its pid may have named
  /// another process when sbd saw it use the folder. A failed read gives an empty table, so with an empty `table`
  /// every process in `users` and `recorded` is foreign.
  ///
  /// Only a delete of the session's folder passes `orphans`. A process of a tree that `OrphanTrees` finds stoppable is
  /// then the session's own whatever the rules above say, because `OrphanTrees` checked every process of that tree. A
  /// tree that it refuses is never the session's own while `OrphanTrees.user` finds somebody who uses it.
  static func classify(
    users: [FolderUser], before: ProcessTable? = nil, table: ProcessTable, recorded: [Int: Int64], sessionId: String,
    startedSince since: Int64, sparing: Set<Int> = [], caller: Set<Int> = [],
    orphans rule: OrphanTrees.Rule? = nil,
    environment: (Int) -> ProcessTable.Environment = { ProcessTable.environment(of: pid_t($0)) },
    argv: (Int) -> [String] = { ProcessTable.argv(of: pid_t($0)) }
  ) -> SessionProcesses {
    guard !table.all.isEmpty else {
      var first: [Int: FolderUser] = [:]
      for user in users where first[user.pid] == nil { first[user.pid] = user }
      let pids = Set(first.keys).union(recorded.keys).sorted()
      return SessionProcesses(foreign: pids.map { ForeignProcess(pid: $0, user: first[$0], reason: .unreadable) })
    }
    let earliest = since * 1000
    let live = { (pid: Int) -> ProcessRow? in table.row(pid).flatMap { $0.isZombie ? nil : $0 } }
    var uses: [Int: FolderUser] = [:]
    for user in users where live(user.pid) != nil && uses[user.pid] == nil { uses[user.pid] = user }

    /// Why the process is not a root of the session's own processes, or nil when R1, R2, or R3 holds. The facts of
    /// the process table come before the environment, so a process gets the same reason whether the kernel shows
    /// its environment or leaves it out.
    func notRoot(_ pid: Int, _ row: ProcessRow) -> Reason? {
      if caller.contains(pid) { return .sentThisRequest }
      if sparing.contains(pid) { return .spared }
      if let start = recorded[pid], start != 0, start == row.startTime { return nil }
      if let before, uses[pid] != nil, before.row(pid)?.startTime != row.startTime { return .startedDuringRead }
      // Only a recorded pid whose start time sbd couldn't read reaches here without a folder use.
      guard let use = uses[pid]?.use else { return .unreadable }
      if row.startTime < earliest { return .startedBefore }
      let env = environment(pid)
      if env.sessionIds.contains(sessionId) { return nil }
      if !row.isOrphan { return .liveParent(row.ppid) }
      switch env {
      case .readable: return env.sessionIds.first.map { .otherSession($0) } ?? .notStartedBySession
      case .unreadable: return .unreadable
      case .hidden: return use == .workingFolder ? nil : .onlyThrough(use)
      }
    }

    var orphans = rule.map {
      OrphanTrees(
        uses: uses, before: before, table: table, startedSince: earliest, sparing: sparing, caller: caller, rule: $0,
        environment: environment, argv: argv)
    }
    let running = recorded.keys.filter { pid in
      guard let row = live(pid), let start = recorded[pid] else { return false }
      return start == 0 || row.startTime == start
    }
    var reasons: [Int: Reason] = [:]
    var roots: [Int] = []
    for pid in Set(uses.keys).union(running).sorted() {
      guard let row = live(pid), orphans?.stoppable[pid] == nil else { continue }
      let refused = orphans?.refused[pid]
      if let reason = notRoot(pid, row) {
        reasons[pid] = refused ?? reason
      } else if refused != nil, let user = orphans?.user(of: pid, environment: environment) {
        reasons[pid] = user
      } else {
        roots.append(pid)
      }
    }

    var own: [Int: Int64] = [:]
    // A reason found for a tree outranks a root's own rule, so a process never moves back into the stop set.
    var held: [Int: Reason] = [:]
    for root in roots {
      let tree = table.descendants(of: [root]).compactMap(live).filter {
        !sparing.contains($0.pid) && !caller.contains($0.pid)
      }
      if tree.contains(where: { $0.tty != ProcessRow.noTerminal }) {
        for row in tree { held[row.pid] = .terminal }
        continue
      }
      for row in tree {
        if Processes.isSSHMaster(argv(row.pid)) { held[row.pid] = .sshMaster } else { own[row.pid] = row.startTime }
      }
    }

    var result = SessionProcesses()
    result.own = own.filter { held[$0.key] == nil }.merging(orphans?.stoppable ?? [:]) { $1 }
    result.foreign = Set(reasons.keys).union(held.keys).subtracting(result.own.keys).sorted().map { pid in
      ForeignProcess(pid: pid, user: uses[pid], reason: held[pid] ?? reasons[pid]!)
    }
    return result
  }

  /// The session's own processes that no other live program waits on: each one that `recorded` holds or that launchd
  /// adopted, and the own processes below those.
  func detached(in table: ProcessTable, recorded: [Int: Int64]) -> [Int: Int64] {
    own.filter { pid, _ in
      var next = pid
      while own[next] != nil, let row = table.row(next) {
        if recorded[next] != nil || row.isOrphan { return true }
        next = row.ppid
      }
      return false
    }
  }

  /// The refusal for foreign processes in the session's folder `cwd`. `again` is the clause, in lower case, that
  /// tells the user how to try again.
  static func refusal(
    _ foreign: [ForeignProcess], in table: ProcessTable, cwd: String, mention: String, again: String
  ) -> String {
    let named = Self.named(foreign.map { ($0.pid, $0.user, $0.reason.description) }, in: table)
    return
      "Processes in \(cwd) that aren't \(mention)'s own still run: \(named). sbd sent them no signal. Stop them, then \(again)."
  }

  /// The error for processes that still run after sbd stopped the session's own processes.
  func failedStop(in table: ProcessTable, mention: String, again: String) -> String {
    let named = Self.named(
      own.keys.sorted().map { ($0, nil, nil) } + foreign.map { ($0.pid, $0.user, $0.reason.description) }, in: table)
    return
      "\(mention)'s processes still run after SIGTERM and SIGKILL: \(named). \(Triage.capitalized(again))."
  }

  /// Names each process as `pid (command, use path, note)`, without the parts that it lacks. It names the first 5
  /// and counts the rest.
  private static func named(_ processes: [(pid: Int, user: FolderUser?, note: String?)], in table: ProcessTable)
    -> String
  {
    var names = processes.prefix(5).map { process in
      let use = process.user.map { "\($0.use.rawValue) \($0.path)" }
      let parts = [table.command(of: process.pid) ?? "?", use, process.note].compactMap { $0 }
      return "\(process.pid) (\(parts.joined(separator: ", ")))"
    }
    if processes.count > 5 { names.append("and \(processes.count - 5) more") }
    return names.joined(separator: ", ")
  }
}
