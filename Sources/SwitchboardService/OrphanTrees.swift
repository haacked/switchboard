import SwitchboardCore

/// The process trees that launchd adopted and whose root works in a session's folder. sbd stops them before it
/// deletes the folder, whoever started them, when it can show that nobody uses them.
struct OrphanTrees {
  /// What sbd needs besides the process table to decide.
  struct Rule {
    /// The ids of every other session that sbd holds.
    var otherSessions: Set<String>
    /// The pids of sbd's tmux servers. One that started after `PaneStop` was recorded holds panes that sbd started
    /// since.
    var servers: Set<Int>
    var links: (ProcessRow) -> ProcessLinks? = { Processes.links(of: $0) }
    /// Whether the process with the pid is an app that can show windows.
    var isApp: (Int) -> Bool = { Processes.isApp($0) }
  }

  /// Why sbd keeps a tree.
  struct Refusal {
    var reason: SessionProcesses.Reason
    /// Whether sbd found somebody who uses the tree. Then the session's id in the root's environment doesn't make the
    /// tree the session's own. Otherwise sbd only lacks proof that nobody does.
    var inUse = false
  }

  /// The start time of each process of the trees to stop.
  private(set) var stoppable: [Int: Int64] = [:]
  /// The other trees, by the pid of the tree's root.
  private(set) var refused: [Int: Refusal] = [:]

  private struct Tree {
    var root: Int
    var rows: [ProcessRow]
    /// What the tree's processes hold open together. Each controlling terminal counts as open.
    var links: ProcessLinks
  }

  /// Sorts the tree below each process of `uses` whose parent is pid 1. The arguments are those of
  /// `SessionProcesses.classify`, with `earliest` in microseconds since the epoch. A tree is stoppable when all of
  /// these hold:
  /// - Its root has its working folder in the session's folder. A terminal app or an editor also has pid 1 as its
  ///   parent, so a process below it, or a file that it has open, never makes it a root.
  /// - `before` lists the root with the same start time, and every process of the tree started at or after
  ///   `earliest`.
  /// - No process of the tree is in `sparing`, in `caller`, or one of sbd's tmux servers, and none is an ssh master.
  ///   None has an environment that names another session, that the kernel refuses to show, or that is empty. An
  ///   empty one may have named another session before the process overwrote it. An environment that macOS hides, as
  ///   for /bin/sh, is allowed.
  /// - No process of the tree is an app that can show windows. Its user needs no terminal.
  /// - A process of the stoppable trees created each terminal that the tree has. So a tmux server's own panes don't
  ///   keep it, and the terminal of a client that is attached to it does.
  /// - Each process that a Unix socket of the tree is connected to is in a stoppable tree, or is outside every tree
  ///   that passed the checks above. One outside must have no terminal, or one that a stoppable tree created. A client
  ///   can relay its terminal over a socket and never pass it on. `ProcessLinks.peers` leaves out macOS's own daemons.
  init(
    uses: [Int: FolderUser], before: ProcessTable?, table: ProcessTable, startedSince earliest: Int64,
    sparing: Set<Int>, caller: Set<Int>, rule: Rule, environment: (Int) -> ProcessTable.Environment,
    argv: (Int) -> [String]
  ) {
    let spared = sparing.union(rule.servers)
    var trees: [Tree] = []
    for (root, user) in uses {
      guard let row = table.row(root), row.isOrphan else { continue }
      let pids = table.descendants(of: [root])
      let rows = pids.sorted().compactMap(table.row).filter { !$0.isZombie }
      if !pids.isDisjoint(with: caller) {
        refused[root] = Refusal(reason: .sentThisRequest)
      } else if !pids.isDisjoint(with: spared) {
        refused[root] = Refusal(reason: .spared, inUse: true)
      } else if before?.row(root)?.startTime != row.startTime {
        refused[root] = Refusal(reason: .startedDuringRead)
      } else if rows.contains(where: { $0.startTime < earliest }) {
        refused[root] = Refusal(reason: .startedBefore)
      } else if user.use != .workingFolder {
        refused[root] = Refusal(reason: .onlyThrough(user.use))
      } else if let refusal = rows.compactMap({ Self.owner(of: $0.pid, rule, environment, argv) }).first {
        refused[root] = refusal
      } else if rows.contains(where: { rule.isApp($0.pid) }) {
        refused[root] = Refusal(reason: .app)
      } else if let links = Self.links(of: rows, rule) {
        trees.append(Tree(root: root, rows: rows, links: links))
      } else {
        refused[root] = Refusal(reason: .unreadableFiles)
      }
    }
    let inside = Set(trees.flatMap(\.rows).map(\.pid))
    // The read of every process's open files is slow, and only a tree with a socket to the outside needs it.
    lazy var outside = table.all.filter { !$0.isZombie && !inside.contains($0.pid) }.compactMap { row in
      rule.links(row).map { (tty: row.tty, sockets: $0.sockets) }
    }
    // Each refusal can take away the terminal or the socket's other end that another tree relies on.
    while let (index, refusal) = Self.firstRefusal(trees, outside: { outside }) {
      refused[trees.remove(at: index).root] = refusal
    }
    for row in trees.flatMap(\.rows) { stoppable[row.pid] = row.startTime }
  }

  /// The refusal for a process that may belong to somebody whatever its terminals show, or nil.
  private static func owner(
    of pid: Int, _ rule: Rule, _ environment: (Int) -> ProcessTable.Environment, _ argv: (Int) -> [String]
  ) -> Refusal? {
    if Processes.isSSHMaster(argv(pid)) { return Refusal(reason: .sshMaster) }
    let environment = environment(pid)
    switch environment {
    case .hidden: return nil
    case .unreadable: return Refusal(reason: .unreadable)
    case .readable([]): return Refusal(reason: .notStartedBySession)
    case .readable:
      return environment.sessionIds.first(where: rule.otherSessions.contains).map {
        Refusal(reason: .otherSession($0), inUse: true)
      }
    }
  }

  /// What the processes of a tree hold open together, or nil when sbd can't read it for each of them.
  private static func links(of rows: [ProcessRow], _ rule: Rule) -> ProcessLinks? {
    var all = ProcessLinks()
    for row in rows {
      guard let tty = row.tty, let links = rule.links(row) else { return nil }
      all.formUnion(links)
      if tty != ProcessRow.noTerminal { all.opened.insert(tty) }
    }
    return all
  }

  /// The index and the refusal of the first tree that something outside `trees` may use, or nil when there is none.
  /// `outside` gives the terminal and the sockets of each process outside the trees that sbd began with. It leaves out
  /// a tree that sbd refused since, so sbd also refuses a tree that is connected to that one.
  private static func firstRefusal(
    _ trees: [Tree], outside: () -> [(tty: Int32?, sockets: Set<UInt64>)]
  ) -> (Int, Refusal)? {
    let all = trees.reduce(into: ProcessLinks()) { $0.formUnion($1.links) }
    if let index = trees.firstIndex(where: { !$0.links.opened.isSubset(of: all.created) }) {
      return (index, Refusal(reason: .terminal, inUse: true))
    }
    let peers = all.peers.subtracting(all.sockets)
    guard !peers.isEmpty else { return nil }
    var found: Set<UInt64> = []
    var withTerminal: Set<UInt64> = []
    for process in outside() {
      found.formUnion(process.sockets)
      let hasTerminal = process.tty.map { $0 != ProcessRow.noTerminal && !all.created.contains($0) } ?? true
      if hasTerminal { withTerminal.formUnion(process.sockets) }
    }
    if let index = trees.firstIndex(where: { !$0.links.peers.intersection(peers).isDisjoint(with: withTerminal) }) {
      return (index, Refusal(reason: .connected, inUse: true))
    }
    return trees.firstIndex { !$0.links.peers.intersection(peers).isSubset(of: found) }.map {
      ($0, Refusal(reason: .connected))
    }
  }
}
