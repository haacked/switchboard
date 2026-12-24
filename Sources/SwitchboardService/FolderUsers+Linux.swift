#if os(Linux)
  import Foundation
  import SwitchboardCore

  extension Processes {
    /// The process's working folder, program, or open file path that matches, checked in that order. An open folder
    /// counts only with `countingFolders`. `unlisted` runs when the kernel doesn't list the open files, and when it
    /// hides what one of the process's links names. `read` gives the path that a link names.
    static func firstUse(
      of pid: pid_t, countingFolders: Bool = false, unlisted: () -> Void = {},
      read: (String) -> String? = Processes.procLink, hides: (String) -> Bool = Processes.isHidden,
      where matches: (String) -> Bool
    ) -> (use: FolderUse, path: String)? {
      let program = ProcessTable.programPath(of: pid)
      if let cwd = read("/proc/\(pid)/cwd"), matches(cwd), !isSSHMultiplexer(pid, program: program) {
        return (.workingFolder, cwd)
      }
      if let program, matches(program) { return (.program, program) }
      if hides("/proc/\(pid)/cwd") { unlisted() }
      let files = try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/fd")
      if files == nil { unlisted() }
      for fd in files ?? [] {
        let link = "/proc/\(pid)/fd/\(fd)"
        guard let path = read(link) else {
          if hides(link) { unlisted() }
          continue
        }
        guard matches(path) else { continue }
        var info = stat()
        guard stat(link, &info) == 0 else {
          if errno != ENOENT { unlisted() }
          continue
        }
        let isFolder = info.st_mode & S_IFMT == S_IFDIR
        guard countingFolders || !isFolder else { continue }
        return (isFolder ? .openFolder : .openFile, path)
      }
      return nil
    }

    /// Whether a link in /proc exists and the kernel refuses to say what it names. It refuses for a process of this
    /// user that has a capability that sbd lacks, and it still lists the open files of that process.
    static func isHidden(_ link: String) -> Bool {
      var byte: CChar = 0
      return readlink(link, &byte, 1) < 0 && errno != ENOENT
    }

    /// Whether the process is this user's and hasn't exited. A zombie has no arguments.
    static func isRunningAsThisUser(_ pid: pid_t) -> Bool {
      var info = stat()
      return stat("/proc/\(pid)", &info) == 0 && info.st_uid == getuid() && !ProcessTable.argv(of: pid).isEmpty
    }
  }
#endif
