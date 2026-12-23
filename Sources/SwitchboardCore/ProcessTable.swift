import Darwin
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

  /// Every process on this Mac, from one `sysctl` call. It runs no program. A failed read gives an empty table.
  public static func readLocal() -> ProcessTable {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
    let stride = MemoryLayout<kinfo_proc>.stride
    // Processes can start between the size call and the read, so the read gets more room and retries on ENOMEM.
    for _ in 0..<3 {
      var size = 0
      guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return ProcessTable() }
      let capacity = (size + size / 10) / stride + 1
      var status: Int32 = 0
      var error: Int32 = 0
      let procs = [kinfo_proc](unsafeUninitializedCapacity: capacity) { buffer, count in
        size = capacity * stride
        status = sysctl(&mib, 3, buffer.baseAddress, &size, nil, 0)
        error = errno
        count = status == 0 ? size / stride : 0
      }
      if status == 0 { return ProcessTable(listing: procs) }
      guard error == ENOMEM else { return ProcessTable() }
    }
    return ProcessTable()
  }

  /// The rows sorted as `ps` sorts them: by terminal device, then pid. A process without a terminal has device -1,
  /// so it comes first. `ps` never lists pid 0, the kernel.
  private init(listing procs: [kinfo_proc]) {
    let listed = procs.lazy.filter { $0.kp_proc.p_pid != 0 }.map(Self.row)
    self.init(nativeRows: listed.sorted { ($0.tty ?? 0, $0.pid) < ($1.tty ?? 0, $1.pid) })
  }

  /// The process and each of its parents up to launchd, nearest first, with one `sysctl` call per process. It reads
  /// every command at once, so the table keeps them after the processes exit.
  public static func ancestors(of pid: Int) -> ProcessTable {
    var rows: [ProcessRow] = []
    var next = pid
    while Processes.isValidPid(next), !rows.contains(where: { $0.pid == next }),
      let kp = Processes.info(of: pid_t(next))
    {
      rows.append(row(kp))
      next = Int(kp.kp_eproc.e_ppid)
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

  private static func row(_ kp: kinfo_proc) -> ProcessRow {
    ProcessRow(
      pid: Int(kp.kp_proc.p_pid), ppid: Int(kp.kp_eproc.e_ppid), pgid: Int(kp.kp_eproc.e_pgid),
      startTime: startTime(kp), isZombie: Int32(kp.kp_proc.p_stat) == SZOMB, tty: kp.kp_eproc.e_tdev)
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
    guard let now = Processes.info(of: id), Self.startTime(now) == row.startTime else { return nil }
    if Int32(now.kp_proc.p_stat) == SZOMB { return "<defunct>" }
    if !argv.isEmpty { return argv.joined(separator: " ") }
    var name = now.kp_proc.p_comm
    return path ?? "(\(Processes.pathString(&name)))"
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

  static func startTime(_ kp: kinfo_proc) -> Int64 {
    let start = kp.kp_proc.p_un.__p_starttime
    return Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
  }

  /// The process's argv as it reads now, which a process can overwrite to rename itself. It is empty when the kernel
  /// refuses the read, as it does for another user's process.
  public static func argv(of pid: pid_t) -> [String] { argv(fromProcArgs: procArgs(of: pid)) }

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

  public static func environment(of pid: pid_t) -> Environment { environment(fromProcArgs: procArgs(of: pid)) }

  /// The process's `KERN_PROCARGS2` buffer, or an empty one when the kernel refuses the read.
  private static func procArgs(of pid: pid_t) -> [UInt8] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
    return [UInt8](unsafeUninitializedCapacity: size) { buffer, count in
      count = sysctl(&mib, 3, buffer.baseAddress, &size, nil, 0) == 0 ? size : 0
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

  /// The path of the process's program, or nil when the kernel can't read it.
  public static func programPath(of pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
  }
}
