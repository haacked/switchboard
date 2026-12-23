import Foundation

/// A process from a process table.
public struct ProcessRow: Sendable, Equatable {
  public var pid: Int
  public var ppid: Int
  public var pgid: Int
  /// Microseconds since the epoch. A row parsed from `ps` text holds 0.
  public var startTime: Int64 = 0
  public var isZombie = false
  /// The device of the controlling terminal, or `noTerminal` for a process without one. A row parsed from `ps` text
  /// holds nil.
  public var tty: Int32? = nil

  /// The device that the kernel reports for a process without a controlling terminal, which C names `NODEV`.
  public static let noTerminal: Int32 = -1

  /// Whether launchd adopted the process: its parent is pid 1, it is not a zombie, and the table holds its start
  /// time. A row parsed from `ps` holds start time 0, so it is no orphan.
  public var isOrphan: Bool { ppid == 1 && !isZombie && startTime > 0 }
}

/// The processes of one machine, from one read.
public struct ProcessTable: Sendable {
  /// Every row, in the order of the read.
  public private(set) var all: [ProcessRow] = []
  private var rows: [Int: ProcessRow] = [:]
  private var childRows: [Int: [ProcessRow]] = [:]
  /// The command of each pid. When it is nil, `command(of:)` reads each command from the kernel when asked.
  private var commands: [Int: String]? = [:]

  public init() {}

  /// A table whose commands `command(of:)` reads from the kernel, with the rows in the given order.
  init(nativeRows: [ProcessRow]) {
    commands = nil
    all.reserveCapacity(nativeRows.count)
    rows.reserveCapacity(nativeRows.count)
    for row in nativeRows { append(row) }
  }

  /// The process and each of its parents up to launchd, nearest first. It reads every command at once, so the table keeps
  /// them after the processes exit.
  public static func ancestors(of pid: Int) -> ProcessTable {
    var rows: [ProcessRow] = []
    var next = pid
    while Processes.isValidPid(next), !rows.contains(where: { $0.pid == next }),
      let entry = Processes.entry(of: pid_t(next))
    {
      rows.append(entry.row)
      next = entry.row.ppid
    }
    var table = ProcessTable(nativeRows: rows)
    table.commands = Dictionary(uniqueKeysWithValues: rows.map { ($0.pid, table.command(of: $0.pid) ?? "") })
    return table
  }

  /// Inserts the pid and each of its parents in this table into `found`. The walk stops at a pid that `found` already
  /// holds and at a pid that the table doesn't list, after it inserts that pid.
  public func insertAncestry(of pid: Int, into found: inout Set<Int>) {
    var next = pid
    while Processes.isValidPid(next), found.insert(next).inserted, let row = row(next) { next = row.ppid }
  }

  /// The rows of `ps` output whose columns are pid, ppid, pgid, and the command. A line without three numbers
  /// is skipped. When two lines name the same pid, `row(_:)` and `command(of:)` answer from the first.
  public static func parse(_ psOutput: String) -> ProcessTable {
    var table = ProcessTable()
    var commands: [Int: String] = [:]
    for line in psOutput.split(separator: "\n") {
      let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
      guard parts.count >= 3, let pid = Int(parts[0]), let ppid = Int(parts[1]), let pgid = Int(parts[2]) else {
        continue
      }
      table.append(ProcessRow(pid: pid, ppid: ppid, pgid: pgid))
      if commands[pid] == nil { commands[pid] = parts.count > 3 ? String(parts[3]) : "" }
    }
    table.commands = commands
    return table
  }

  private mutating func append(_ row: ProcessRow) {
    all.append(row)
    childRows[row.ppid, default: []].append(row)
    if rows[row.pid] == nil { rows[row.pid] = row }
  }

  /// The processes whose parent is the pid, in the order of the read.
  public func children(of pid: Int) -> [ProcessRow] { childRows[pid] ?? [] }

  public func row(_ pid: Int) -> ProcessRow? { rows[pid] }

  /// The command line of the process. It is nil for a pid that the table does not list.
  ///
  /// A table from `readLocal()` reads the command when asked, as `ps` prints it. A row that the read listed as a
  /// zombie gives `<defunct>`. For any other row, the command is argv joined with spaces. When argv is unreadable, as
  /// another user's is, the command is the program's path, else the process's name in parentheses. After it reads the
  /// command, it reads the process's start time again. The command is nil when that start time differs from the
  /// row's or when the process is gone, because then the pid names another process or none.
  public func command(of pid: Int) -> String? {
    if let commands { return commands[pid] }
    guard let row = rows[pid], let id = pid_t(exactly: pid) else { return nil }
    if row.isZombie { return "<defunct>" }
    let argv = Self.argv(of: id)
    let path = argv.isEmpty ? Self.programPath(of: id) : nil
    guard let now = Processes.entry(of: id), now.row.startTime == row.startTime else { return nil }
    if now.row.isZombie { return "<defunct>" }
    if !argv.isEmpty { return argv.joined(separator: " ") }
    return path ?? "(\(now.name))"
  }

  /// Every pid in `roots` and every process below them.
  public func descendants(of roots: [Int]) -> Set<Int> {
    var found = Set(roots)
    var level = roots
    while !level.isEmpty {
      level = level.flatMap { children(of: $0) }.map(\.pid).filter { found.insert($0).inserted }
    }
    return found
  }

  /// What a process's `KERN_PROCARGS2` buffer shows of its environment.
  public enum Environment: Equatable, Sendable {
    /// The variables as they were when the process ran exec, one `NAME=value` string each. A process that overwrote
    /// its own title and environment, as a daemon that retitles itself does, shows none.
    case readable([String])
    /// The kernel left the environment out of the buffer, which then ends with the last argument. It does this for
    /// a program that ships with macOS, such as /bin/sh. Whether it does depends on the Mac: it does on a
    /// developer's Mac and doesn't on a CI runner.
    case hidden
    /// The kernel refused the read, as it does for another user's process, or the buffer ends before its last
    /// argument.
    case unreadable

    /// The variables, or none when sbd can't see them.
    public var variables: [String] {
      if case .readable(let variables) = self { variables } else { [] }
    }

    /// The value of each `SB_SESSION_ID` variable.
    public var sessionIds: [String] {
      let prefix = "SB_SESSION_ID="
      return variables.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }
  }

  /// The argv in a `KERN_PROCARGS2` buffer, read as `ps` reads it. The parse stops at the end of the buffer, so it is
  /// empty for a buffer that ends before its first argument.
  static func argv(fromProcArgs buffer: [UInt8]) -> [String] { argvAndRest(buffer).argv }

  /// The environment in a `KERN_PROCARGS2` buffer. An empty string ends it.
  static func environment(fromProcArgs buffer: [UInt8]) -> Environment {
    guard var rest = argvAndRest(buffer).rest else { return .unreadable }
    if rest.isEmpty { return .hidden }
    var environment: [String] = []
    while let end = rest.firstIndex(of: 0), end > rest.startIndex {
      environment.append(String(decoding: rest[..<end], as: UTF8.self))
      rest = rest[(end + 1)...]
    }
    return .readable(environment)
  }

  /// The argv in a `KERN_PROCARGS2` buffer and the bytes after it, which hold the environment. The buffer holds
  /// argc, the program path, NUL padding, argv, and then the environment. `rest` is nil unless the buffer holds
  /// every argument.
  private static func argvAndRest(_ buffer: [UInt8]) -> (argv: [String], rest: ArraySlice<UInt8>?) {
    let argcSize = MemoryLayout<Int32>.size
    guard buffer.count >= argcSize else { return ([], nil) }
    let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    guard argc > 0, let pathEnd = buffer[argcSize...].firstIndex(of: 0) else { return ([], nil) }
    // An empty argv[0] reads as padding, as it does in ps.
    var rest = buffer[pathEnd...].drop { $0 == 0 }
    var args: [String] = []
    while args.count < argc, let end = rest.firstIndex(of: 0) {
      args.append(String(decoding: rest[..<end], as: UTF8.self))
      rest = rest[(end + 1)...]
    }
    return (args, args.count == argc ? rest : nil)
  }

  /// The row and the program name in Linux's /proc/<pid>/stat, or nil when a field is missing. `bootTime` is in
  /// microseconds since the epoch. The parser compiles on macOS too, so the macOS tests cover it.
  static func entry(
    of pid: pid_t, fromStat bytes: [UInt8], bootTime: Int64, ticksPerSecond: Int64
  ) -> (row: ProcessRow, name: String)? {
    // The name is in parentheses, and it can hold spaces and parentheses. The search compares bytes, because a String
    // joins a parenthesis with a combining mark next to it into one Character.
    guard let open = bytes.firstIndex(of: UInt8(ascii: "(")), let close = bytes.lastIndex(of: UInt8(ascii: ")")),
      open < close
    else { return nil }
    // proc_pid_stat(5) numbers the state as field 3, which is index 0 here.
    let fields = bytes[(close + 1)...].split(separator: UInt8(ascii: " "), maxSplits: 20).map {
      String(decoding: $0, as: UTF8.self)
    }
    guard fields.count > 19, let ppid = Int(fields[1]), let pgid = Int(fields[2]), let tty = Int32(fields[4]),
      let start = Int64(fields[19])
    else { return nil }
    let row = ProcessRow(
      pid: Int(pid), ppid: ppid, pgid: pgid, startTime: bootTime + start * 1_000_000 / ticksPerSecond,
      isZombie: fields[0] == "Z", tty: tty == 0 ? ProcessRow.noTerminal : tty)
    return (row, String(decoding: bytes[(open + 1)..<close], as: UTF8.self))
  }
}
