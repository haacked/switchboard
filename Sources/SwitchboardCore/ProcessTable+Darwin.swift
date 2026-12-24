#if os(macOS)
  import Darwin
  import Foundation

  extension ProcessTable {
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

    static func row(_ kp: kinfo_proc) -> ProcessRow {
      ProcessRow(
        pid: Int(kp.kp_proc.p_pid), ppid: Int(kp.kp_eproc.e_ppid), pgid: Int(kp.kp_eproc.e_pgid),
        startTime: startTime(kp), isZombie: Int32(kp.kp_proc.p_stat) == SZOMB, tty: kp.kp_eproc.e_tdev)
    }

    static func startTime(_ kp: kinfo_proc) -> Int64 {
      let start = kp.kp_proc.p_un.__p_starttime
      return Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
    }

    /// The process's argv as it reads now, which a process can overwrite to rename itself. It is empty when the kernel
    /// refuses the read, as it does for another user's process.
    public static func argv(of pid: pid_t) -> [String] { argv(fromProcArgs: procArgs(of: pid)) }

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

    /// The path of the process's program, or nil when the kernel can't read it.
    public static func programPath(of pid: pid_t) -> String? {
      var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
      return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }
  }

  extension Processes {
    /// The process's entry in the kernel's process table, which `sysctl` reads for every user's process. It is nil when
    /// no process has the pid.
    static func info(of pid: pid_t) -> kinfo_proc? {
      var info = kinfo_proc()
      var size = MemoryLayout<kinfo_proc>.stride
      var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
      guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
      return info
    }

    /// The process's row and the kernel's name for its program, or nil when no process has the pid.
    static func entry(of pid: pid_t) -> (row: ProcessRow, name: String)? {
      guard let info = info(of: pid) else { return nil }
      var name = info.kp_proc.p_comm
      return (ProcessTable.row(info), pathString(&name))
    }
  }
#endif
