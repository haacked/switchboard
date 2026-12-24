#if os(macOS)
  import Darwin
  import Foundation
  import SwitchboardCore

  extension Processes {
    static func allPids() -> [pid_t] {
      let count = proc_listallpids(nil, 0)
      guard count > 0 else { return [] }
      // Processes can start between the two calls.
      var pids = [pid_t](repeating: 0, count: Int(count) + 256)
      let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
      return n > 0 ? pids.prefix(Int(n)).filter { $0 > 0 } : []
    }

    /// The process's working folder, program, or open file path that matches, checked in that order.
    static func firstUse(of pid: pid_t, where matches: (String) -> Bool) -> (use: FolderUse, path: String)? {
      let program = ProcessTable.programPath(of: pid)
      var vnodes = proc_vnodepathinfo()
      let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
      if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnodes, size) == size {
        let cwd = pathString(&vnodes.pvi_cdir.vip_path)
        if matches(cwd), !isSSHMultiplexer(pid, program: program) { return (.workingFolder, cwd) }
      }
      if let program, matches(program) { return (.program, program) }
      for fd in openFiles(of: pid) ?? [] where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
        guard case .read(var info) = fdInfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, vnode_fdinfowithpath()) else {
          continue
        }
        guard info.pvip.vip_vi.vi_stat.vst_mode & S_IFMT != S_IFDIR else { continue }
        let path = pathString(&info.pvip.vip_path)
        if matches(path) { return (.openFile, path) }
      }
      return nil
    }
  }
#endif
