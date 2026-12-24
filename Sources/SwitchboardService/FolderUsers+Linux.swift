#if os(Linux)
  import Foundation
  import SwitchboardCore

  extension Processes {
    /// The process's working folder, program, or open file path that matches, checked in that order.
    static func firstUse(of pid: pid_t, where matches: (String) -> Bool) -> (use: FolderUse, path: String)? {
      let program = ProcessTable.programPath(of: pid)
      if let cwd = procLink("/proc/\(pid)/cwd"), matches(cwd), !isSSHMultiplexer(pid, program: program) {
        return (.workingFolder, cwd)
      }
      if let program, matches(program) { return (.program, program) }
      for fd in (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/fd")) ?? [] {
        let link = "/proc/\(pid)/fd/\(fd)"
        guard let path = procLink(link), matches(path) else { continue }
        var info = stat()
        guard stat(link, &info) == 0, info.st_mode & S_IFMT != S_IFDIR else { continue }
        return (.openFile, path)
      }
      return nil
    }
  }
#endif
