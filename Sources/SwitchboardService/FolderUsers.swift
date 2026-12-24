import Foundation
import SwitchboardCore

/// How a process uses a folder.
enum FolderUse: String, Sendable {
  case workingFolder = "cwd"
  case program
  case openFile = "open file"
}

/// A process that uses a folder, how it uses it, and the path inside the folder that it uses.
struct FolderUser: Sendable, Equatable {
  var pid: Int
  var use: FolderUse
  var path: String
}

extension Processes {
  /// The processes other than this one whose working folder, program, or an
  /// open file is `folder` or inside it. An open directory is not an open
  /// file. open(2) refuses to open a directory for writing, so a process that
  /// only holds directories open, as a file watcher does, can't write through
  /// them. The working folder of a background ssh multiplexer is not a use,
  /// because ssh never reads or writes it after it starts. macOS lets a
  /// process read only its own user's processes, so the processes of root and
  /// of other users are left out. For a process whose working folder was
  /// deleted, the kernel still reports the path that the folder had, so a
  /// folder that doesn't exist has users too.
  static func using(_ folder: String) -> [FolderUser] {
    guard let root = kernelPath(folder) else { return [] }
    let me = getpid()
    return allPids().filter { $0 != me }.compactMap { pid in
      firstUse(of: pid) { $0 == root || $0.hasPrefix(root + "/") }.map {
        FolderUser(pid: Int(pid), use: $0.use, path: $0.path)
      }
    }
  }

  /// The path as the kernel reports it, with every symlink resolved. For a path that doesn't exist, it resolves the
  /// deepest folder above it that does. It is nil for a relative path, and for one that can't be read.
  private static func kernelPath(_ path: String) -> String? {
    guard path.hasPrefix("/") else { return nil }
    if let real = realPath(path) { return real }
    guard errno == ENOENT else { return nil }
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent().path
    guard parent != path, let real = kernelPath(parent) else { return nil }
    return (real as NSString).appendingPathComponent(url.lastPathComponent)
  }

  /// Whether the process is the background master that ssh starts for
  /// ControlPersist. That master renames itself `ssh: <socket> [mux]`.
  static func isSSHMultiplexer(_ pid: pid_t, program: String?) -> Bool {
    guard let program, (program as NSString).lastPathComponent == "ssh" else { return false }
    return isSSHMaster(ProcessTable.argv(of: pid))
  }

  /// Whether argv is that of the background master that ssh starts for ControlPersist. That master renames itself
  /// `ssh: <socket> [mux]`. Other connections to its host go through it.
  static func isSSHMaster(_ argv: [String]) -> Bool {
    guard let name = argv.first else { return false }
    return name.hasPrefix("ssh: ") && name.hasSuffix(" [mux]")
  }
}
