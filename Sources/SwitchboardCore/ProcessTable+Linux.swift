#if os(Linux)
  import Foundation

  /// Reads a /proc file with read(2). Foundation sizes its buffer from an earlier read, and it overruns the buffer
  /// when the file has grown since.
  func readProcFile(_ path: String) -> [UInt8]? {
    let fd = open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = read(fd, &chunk, chunk.count)
      if count > 0 {
        bytes += chunk[..<count]
      } else if count == 0 {
        return bytes
      } else if errno != EINTR {
        return nil
      }
    }
  }

  extension Processes {
    /// Every pid in /proc. A failed read gives none.
    public static func allPids() -> [pid_t] {
      ((try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []).compactMap { pid_t($0) }
    }

    /// The path that a link in /proc names. The kernel adds " (deleted)" to the path of a file that is gone.
    public static func procLink(_ link: String) -> String? {
      guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: link) else { return nil }
      let suffix = " (deleted)"
      return path.hasSuffix(suffix) && !FileManager.default.fileExists(atPath: path)
        ? String(path.dropLast(suffix.count)) : path
    }

    /// When the kernel booted, in microseconds since the epoch. One read serves the whole run, because the kernel
    /// derives the value from the clock, and a clock change would move every start time.
    private static let bootTime: Int64? = {
      let text = String(decoding: readProcFile("/proc/stat") ?? [], as: UTF8.self)
      let line = text.split(separator: "\n").first { $0.hasPrefix("btime ") }
      return line.flatMap { Int64($0.dropFirst("btime ".count)) }.map { $0 * 1_000_000 }
    }()
    private static let ticksPerSecond = Int64(sysconf(Int32(_SC_CLK_TCK)))

    /// The process's row and the kernel's name for its program, or nil when no process has the pid.
    static func entry(of pid: pid_t) -> (row: ProcessRow, name: String)? {
      guard let bootTime, let bytes = readProcFile("/proc/\(pid)/stat") else { return nil }
      let text = String(decoding: bytes, as: UTF8.self)
      // The name is in parentheses, and it can hold spaces and parentheses.
      guard let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close else { return nil }
      // proc_pid_stat(5) numbers the state as field 3, which is index 0 here.
      let fields = text[text.index(after: close)...].split(separator: " ", maxSplits: 20)
      guard fields.count > 19, let ppid = Int(fields[1]), let pgid = Int(fields[2]), let tty = Int32(fields[4]),
        let start = Int64(fields[19])
      else { return nil }
      let row = ProcessRow(
        pid: Int(pid), ppid: ppid, pgid: pgid, startTime: bootTime + start * 1_000_000 / ticksPerSecond,
        isZombie: fields[0] == "Z", tty: tty == 0 ? ProcessRow.noTerminal : tty)
      return (row, String(text[text.index(after: open)..<close]))
    }
  }

  extension ProcessTable {
    /// Every process, sorted by terminal device, then pid. A failed read gives an empty table.
    public static func readLocal() -> ProcessTable {
      let rows = Processes.allPids().compactMap { Processes.entry(of: $0)?.row }
      return ProcessTable(nativeRows: rows.sorted { ($0.tty ?? 0, $0.pid) < ($1.tty ?? 0, $1.pid) })
    }

    /// The process's argv as it reads now, which a process can overwrite to rename itself. It is empty for a zombie and
    /// for a kernel thread.
    public static func argv(of pid: pid_t) -> [String] { strings(readProcFile("/proc/\(pid)/cmdline") ?? []) }

    public static func environment(of pid: pid_t) -> Environment {
      // A zombie's environ reads as empty, as its cmdline does.
      guard !argv(of: pid).isEmpty, let bytes = readProcFile("/proc/\(pid)/environ") else { return .unreadable }
      return .readable(strings(bytes).filter { !$0.isEmpty })
    }

    /// The path of the process's program, or nil when the kernel can't read it.
    public static func programPath(of pid: pid_t) -> String? { Processes.procLink("/proc/\(pid)/exe") }

    /// The strings that each end with a NUL byte. A last string without one counts too.
    private static func strings(_ bytes: [UInt8]) -> [String] {
      var parts = bytes.split(separator: 0, omittingEmptySubsequences: false).map {
        String(decoding: $0, as: UTF8.self)
      }
      if parts.last == "" { parts.removeLast() }
      return parts
    }
  }
#endif
